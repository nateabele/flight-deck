import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The app's file locks from end to end: a real `SessionStore`, `SwarmService`, `LockService` and
/// `FleetService` over a real control socket, a real repository, and in the last tests the built
/// `flightdeck`. Everything is in a temp folder.
@MainActor
private final class LockWiringRig {
    let files: LockCLIRig
    let preferences = PreferencesStore(persistence: nil)
    let store: SessionStore
    let harness: FleetTestHarness
    let backend = FakeSwarmBackend(log: SwarmCallLog())
    var swarm: SwarmService!
    var project: URL { files.repo }
    var state: URL { files.root.appendingPathComponent("state", isDirectory: true) }

    init() throws {
        files = try LockCLIRig()
        try files.commit(["a.txt": "1\n", "b.txt": "1\n"])
        store = SessionStore(provider: nil, persistence: nil, preferences: preferences,
                             flywheelObserveReads: FlywheelReadCommands(runner: MultiRunner()),
                             swarmsRoot: files.root.appendingPathComponent("state", isDirectory: true))
        store.transcriptsRootOverride = files.root.appendingPathComponent("transcripts")
        store.codexIndexURLOverride = files.root.appendingPathComponent("session_index.jsonl")
        harness = FleetTestHarness(store: store)
        // Agents hold only their own session's reach, whatever this Mac's own setting is.
        harness.service.scopeLevel = { .full }
        preferences.setProjectSettings(project.path, ProjectSettings(flywheelEnabled: true))
    }

    func remove() async {
        await store.lockService.settle()
        harness.service.stop()
        files.remove()
    }

    func tab(_ name: String) -> Session {
        store.newSession(in: project, flywheelIdentity: FlywheelIdentity(agentName: name, project: project.standardizedFileURL.path))
    }

    /// A swarm, not stopped, whose agents are these tabs, and the app listening.
    func start(_ agents: [(session: UUID, name: String, task: String?)], state: SwarmState = .running) async throws {
        let records = agents.map {
            SwarmAgentRecord(session: $0.session, agentName: $0.name, block: SwarmFixtures.block(), lease: nil,
                             task: $0.task, state: $0.task == nil ? .idle : .working, stateSince: Date())
        }
        for agent in agents {
            if let task = agent.task { backend.statuses[task] = TaskStatusReading(status: "in_progress", assignee: agent.name) }
        }
        let saved = SwarmStore(root: self.state)
        saved.save([SwarmRecord(id: UUID(), project: project.path, cap: 4, poolCaps: [:], filter: .allReady,
                                state: state, agents: records, createdAt: Date())])
        swarm = SwarmService(store: saved, backend: backend, launcher: FakeSwarmAgentLauncher(log: SwarmCallLog()),
                             spawner: nil, host: store, registry: store.routingCapabilities, clock: nil)
        store.useSwarmService(swarm)
        store.restoreSwarmsIfPresent()
        await swarm.settle()
        await store.lockService.settle()
        try await harness.service.startLocal(at: URL(fileURLWithPath: files.socket))
    }

    func token(_ session: UUID) -> String { ControlEnvironment.token(for: session, secret: harness.service.controlSecret) }

    /// One request over the socket; nil when there was no lock reply to it.
    func ask(_ op: String, _ paths: [String], caller: String?, checkout: String? = nil) async -> WireLockReply? {
        let client = FleetClient(localCaller: caller)
        defer { client.disconnect() }
        return await withCheckedContinuation { done in
            var answered = false
            func answer(_ reply: WireLockReply?) {
                guard !answered else { return }
                answered = true
                done.resume(returning: reply)
            }
            client.onReady = { [project] in
                _ = client.send(.lock(WireLockRequest(op: op, paths: paths.map { op == "check" ? $0 : project.path + "/" + $0 }, checkout: checkout)))
            }
            client.onFrame = { frame in
                switch frame {
                case .lock(_, let reply): answer(reply)
                case .err: answer(nil)
                default: break
                }
            }
            client.connect(toLocal: files.socket, lastSeq: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { answer(nil) }
        }
    }

    func edit(_ path: String, as session: UUID?) async -> WireLockReply? {
        await ask("edit", [path], caller: session.map(token))
    }

    func cli(_ arguments: String..., as session: UUID?, stdin: String = "") async throws -> LockCLIRig.Run {
        var environment = ["FLIGHT_DECK_CONTROL_SOCKET": files.socket]
        if let session {
            environment["FLIGHT_DECK_CALLER"] = token(session)
            environment["FLIGHT_DECK_SESSION_ID"] = session.uuidString
        }
        return try await files.flightdeck(arguments, cwd: project, stdin: .data(Data(stdin.utf8)), environment: environment)
    }

    func hook(_ path: String, as session: UUID?) async throws -> LockCLIRig.Run {
        try await cli("lock", "edit-hook", "--agent", "claude", as: session,
                      stdin: #"{"cwd":"\#(project.path)","tool_name":"Edit","tool_input":{"file_path":"\#(project.path)/\#(path)"}}"#)
    }

    /// The locks as they are on disk.
    var saved: [String] {
        let folder = state.appendingPathComponent("locks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.flatMap { name -> [String] in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
            return (file["locks"] as? [[String: Any]] ?? []).compactMap { $0["resource"] as? String }
        }.sorted()
    }
}

@MainActor
final class LockWiringTests: XCTestCase {
    private var rig: LockWiringRig!
    private var a: UUID!
    private var b: UUID!
    private var mine: UUID!

    override func setUp() async throws {
        rig = try LockWiringRig()
        a = rig.tab("CopperDuck").id
        b = rig.tab("BlueLake").id
        mine = rig.store.newSession(in: rig.project).id
    }

    override func tearDown() async throws {
        await rig.remove()
        rig = nil
    }

    private func startBoth() async throws {
        try await rig.start([(a, "CopperDuck", "fx-1"), (b, "BlueLake", "fx-2")])
    }

    // MARK: Who is answered what

    func testTheSocketAnswersAnEditFromASwarmAgent() async throws {
        try await startBoth()
        let first = await rig.edit("a.txt", as: a)
        XCTAssertEqual(first?.status, "ok", "the very first edit after a launch is locked")
        let second = await rig.edit("a.txt", as: b)
        XCTAssertEqual(second?.status, "held")
        XCTAssertEqual(second?.locks.map(\.agent), ["CopperDuck"])
        XCTAssertEqual(second?.locks.map(\.task), ["fx-1"])
        let hand = await rig.edit("a.txt", as: mine)
        XCTAssertEqual(hand?.status, "unmanaged")
        let shell = await rig.edit("a.txt", as: nil)
        XCTAssertEqual(shell?.status, "unmanaged")
        let forged = await rig.ask("edit", ["a.txt"], caller: "forged")
        XCTAssertEqual(forged?.status, "unmanaged", "a bad token never stops an edit")
    }

    /// An agent with no task, and a project that is off, are unmanaged.
    func testOnlyAHeldTaskInALiveSwarmIsManaged() async throws {
        try await rig.start([(a, "CopperDuck", "fx-1"), (b, "BlueLake", nil)])
        let held = await rig.edit("a.txt", as: a)
        XCTAssertEqual(held?.status, "ok")
        let idle = await rig.edit("a.txt", as: b)
        XCTAssertEqual(idle?.status, "unmanaged")
        rig.preferences.setProjectSettings(rig.project.path, ProjectSettings(flywheelEnabled: nil))
        let off = await rig.edit("b.txt", as: a)
        XCTAssertEqual(off?.status, "unmanaged")
    }

    func testAStoppedSwarmsAgentsAreUnmanaged() async throws {
        try await rig.start([(a, "CopperDuck", "fx-1"), (b, "BlueLake", "fx-2")], state: .stopped)
        // As a later edit would find it: the project's checkout is known.
        rig.store.lockService.prepare(project: rig.project.path)
        await rig.store.lockService.settle()
        for session in [a!, b!] {
            let reply = await rig.edit("a.txt", as: session)
            XCTAssertEqual(reply?.status, "unmanaged")
        }
    }

    func testADenialMarksTheRowContested() async throws {
        try await startBoth()
        _ = await rig.edit("a.txt", as: a)
        XCTAssertNil(rig.swarm.contest(for: b))
        _ = await rig.edit("a.txt", as: b)
        let contest = try XCTUnwrap(rig.swarm.contest(for: b))
        XCTAssertEqual(contest.holder, "CopperDuck")
        XCTAssertEqual(contest.file, "a.txt")
        XCTAssertNotNil(contest.heldSince, "the lock itself is found")
        XCTAssertNil(rig.swarm.contest(for: a))
    }

    /// codex runs its hooks in a process that all its tabs share, so the thread says which tab it is.
    func testACodexThreadIsResolvedToItsTab() async throws {
        let transport = ScriptedCodex()
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        adapter.sharedSocketPath = "/tmp/codex.sock"
        // Preferences' own account, not nil: an override nothing finds would start the real codex.
        let account = try XCTUnwrap(rig.preferences.account(for: .codex, project: rig.project.path)?.id)
        for key in [account, nil] { rig.store.overrideAdapter(adapter, for: .codex, account: key) }
        let codex = try await rig.store.createSession(agent: .codex, in: rig.project.path, selecting: false).get()
        let name = try XCTUnwrap(rig.store.session(for: codex)?.flywheelIdentity?.agentName)
        try await rig.start([(a, "CopperDuck", "fx-1"), (codex, name, "fx-2")])
        _ = await rig.edit("a.txt", as: a)

        let patch = #"{"session_id":"\#(ScriptedCodex.thread)","cwd":"\#(rig.project.path)","tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: FILE\n@@\n-1\n+2\n*** End Patch"}}"#
        func hook(_ file: String, thread: String = ScriptedCodex.thread) async throws -> LockCLIRig.Run {
            let payload = patch.replacingOccurrences(of: "FILE", with: file).replacingOccurrences(of: ScriptedCodex.thread, with: thread)
            return try await rig.cli("lock", "edit-hook", "--agent", "codex", as: a, stdin: payload)
        }
        let denied = try await hook("a.txt")
        XCTAssertEqual(denied.status, 2, "the tab that started the shared process holds it; this thread does not")
        XCTAssertTrue(denied.stderr.hasPrefix("Flight Deck: a.txt is being edited by CopperDuck"), denied.stderr)
        let stranger = try await hook("a.txt", thread: UUID().uuidString.lowercased())
        XCTAssertEqual(stranger.status, 0, "a thread of no tab is nobody's")
        let taken = try await hook("b.txt")
        XCTAssertEqual(taken.status, 0)
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).map { "\($0.pattern) \($0.holder)" }.sorted(),
                       ["a.txt CopperDuck", "b.txt \(name)"])
    }

    // MARK: What the rest of the app asks

    func testTheSwarmReadsTheLocksAsWhatItsAgentsHold() async throws {
        try await startBoth()
        let key = SwarmService.key(rig.project.path)
        XCTAssertEqual(rig.swarm.reservationsLookup(key)?.count, 0, "known to be none")
        _ = await rig.edit("a.txt", as: a)
        XCTAssertEqual(rig.swarm.reservationsLookup(key)?.map { "\($0.pattern) \($0.holder)" }, ["a.txt CopperDuck"])
    }

    func testAReclaimedTasksLocksAreFreed() async throws {
        try await startBoth()
        _ = await rig.edit("a.txt", as: a)
        _ = await rig.edit("b.txt", as: b)
        rig.store.intakeService.releaseTaskLocks(rig.project.path, "fx-1")
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).map(\.pattern), ["b.txt"])
    }

    func testAClosedTasksLocksAreFreed() async throws {
        try await startBoth()
        _ = await rig.edit("a.txt", as: a)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "CopperDuck")
        await rig.store.lockService.sweep()
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).count, 1, "its agent still has it")
        // The agent went on to another task, and the lock's own task was closed.
        let record = try XCTUnwrap(rig.swarm.allRecords.first)
        _ = await rig.swarm.turnOff(project: rig.project.path)
        XCTAssertEqual(rig.swarm.record(id: record.id)?.state, .stopped)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "CopperDuck")
        await rig.store.lockService.sweep()
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).count, 0)
    }

    func testTurnOffFreesTheLocksAndNoMoreAreTaken() async throws {
        try await startBoth()
        _ = await rig.edit("a.txt", as: a)
        _ = await rig.edit("b.txt", as: b)
        let report = await rig.store.turnOffFlightControl(project: rig.project.path)
        XCTAssertEqual(report.locksFreed, 2)
        let after = await rig.edit("a.txt", as: a)
        XCTAssertEqual(after?.status, "unmanaged")
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).count, 0)
    }

    /// Saved at most once a second, so a quit must write what is left.
    func testQuitSavesTheLastSecondsLocks() async throws {
        try await startBoth()
        _ = await rig.edit("a.txt", as: a)
        _ = await rig.edit("b.txt", as: b)
        XCTAssertEqual(rig.saved, ["a.txt"], "the second is not on disk yet")
        let started = Date()
        await rig.store.reapAllForQuit()
        XCTAssertEqual(rig.saved, ["a.txt", "b.txt"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "and quitting waits on nothing")
    }

    func testAQuitBuildsNoLocks() async throws {
        await rig.store.reapAllForQuit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.state.path))
    }

    // MARK: The built CLI

    func testTheRealCommandsAgainstTheRealLocks() async throws {
        try await startBoth()
        func lines(_ run: LockCLIRig.Run) -> String { run.stdout + run.stderr }

        // Edit: free, held, unmanaged.
        let free = try await rig.hook("a.txt", as: a)
        XCTAssertEqual(lines(free), "")
        XCTAssertEqual(free.status, 0)
        try rig.files.write("a.txt", "2\n")
        let held = try await rig.hook("a.txt", as: b)
        XCTAssertTrue(held.stdout.hasPrefix(#"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","#), held.stdout)
        XCTAssertTrue(held.stdout.contains("a.txt is being edited by CopperDuck (task fx-1)"), held.stdout)
        for who in [mine, nil] {
            let unmanaged = try await rig.hook("a.txt", as: who)
            XCTAssertEqual(unmanaged.status, 0)
            XCTAssertEqual(lines(unmanaged), "")
        }

        // List and why.
        let list = try await rig.cli("lock", "list", "--json", as: b)
        XCTAssertEqual(list.status, 0, list.stderr)
        for part in ["a.txt", "CopperDuck", "fx-1", "exclusive"] { XCTAssertTrue(list.stdout.contains(part), list.stdout) }
        let why = try await rig.cli("lock", "why", "a.txt", as: b)
        XCTAssertEqual(why.status, 1)
        XCTAssertEqual(why.stdout, "a.txt is being edited by CopperDuck (task fx-1).\n")

        // Check: the index is one, whoever commits it.
        try rig.files.git("add", "a.txt")
        let mineToCommit = try await rig.cli("lock", "check", "--staged", as: a)
        XCTAssertEqual(mineToCommit.status, 0, lines(mineToCommit))
        let refused = try await rig.cli("lock", "check", "--staged", as: b)
        XCTAssertEqual(refused.status, 1)
        XCTAssertTrue(refused.stderr.hasPrefix("Flight Deck refused this commit: a.txt is being edited by CopperDuck (task fx-1)."), refused.stderr)
        for who in [mine, nil] {
            let person = try await rig.cli("lock", "check", "--staged", as: who)
            XCTAssertEqual(person.status, 0, "a person's own commit is never refused")
        }

        // Wait, through a commit.
        let rig = self.rig!
        let waiter = b!
        async let waiting = rig.cli("lock", "wait", "a.txt", "--timeout", "60", as: waiter)
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).map(\.holder), ["CopperDuck"])
        try rig.files.git("commit", "-qm", "a", "--", "a.txt")
        let waited = try await waiting
        XCTAssertEqual(waited.status, 0, lines(waited))
        XCTAssertEqual(waited.stdout, "a.txt is yours to edit.\n")
        XCTAssertGreaterThan(waited.seconds, 3)

        // Now it is the other's.
        let back = try await rig.hook("a.txt", as: a)
        XCTAssertTrue(back.stdout.contains("a.txt is being edited by BlueLake (task fx-2)"), back.stdout)
        let notYours = try await rig.cli("lock", "release", "a.txt", as: a)
        XCTAssertEqual(notYours.status, 1)
        let released = try await rig.cli("lock", "release", "a.txt", as: b)
        XCTAssertEqual(released.stdout, "Released a.txt.\n", released.stderr)
        XCTAssertEqual(released.status, 0)
        let none = try await rig.cli("lock", "list", "--json", as: nil)
        XCTAssertEqual(none.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "[]")
        let again = try await rig.hook("a.txt", as: a)
        XCTAssertEqual(lines(again), "")
    }
}

/// codex's app-server: one thread, always the same.
private final class ScriptedCodex: CodexTransport {
    nonisolated static let thread = "01a01269-baa6-7493-8d15-8fa21bcb602b"
    var onLine: ((String) -> Void)?
    func send(_ line: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let id = object["id"] as? Int else { return }
        if object["method"] as? String == "thread/start" {
            onLine?(#"{"id":\#(id),"result":{"thread":{"id":"\#(Self.thread)","cwd":"/tmp","path":"/r/x.jsonl"}}}"#)
        } else {
            onLine?(#"{"id":\#(id),"result":{}}"#)
        }
    }
}
