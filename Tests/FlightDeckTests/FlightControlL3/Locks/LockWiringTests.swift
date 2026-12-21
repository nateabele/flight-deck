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
    /// Agents whose task was taken back, for `start`.
    var returned: Set<UUID> = []
    var project: URL { files.repo }
    /// The app's state folder, which its socket is in.
    var state: URL { files.root }

    init() throws {
        files = try LockCLIRig()
        try files.commit(["a.txt": "1\n", "b.txt": "1\n"])
        store = SessionStore(provider: nil, persistence: nil, preferences: preferences,
                             flywheelObserveReads: FlywheelReadCommands(runner: MultiRunner()),
                             swarmsRoot: files.root)
        store.transcriptsRootOverride = files.root.appendingPathComponent("transcripts")
        store.codexIndexURLOverride = files.root.appendingPathComponent("session_index.jsonl")
        harness = FleetTestHarness(store: store)
        // Whatever reach this Mac's own settings give an agent.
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
    /// `lane`: a second swarm's agent, on its branch.
    func start(_ agents: [(session: UUID, name: String, task: String?)], state: SwarmState = .running, listening: Bool = true,
               lane: (agent: SwarmAgentRecord, ref: LaneRef)? = nil) async throws {
        let records = agents.map {
            var agent = SwarmAgentRecord(session: $0.session, agentName: $0.name, block: SwarmFixtures.block(), lease: nil,
                                         task: $0.task, state: $0.task == nil ? .idle : .working, stateSince: Date())
            if returned.contains($0.session) { agent.state = .done; agent.marker = SwarmAgentRecord.returnedMarker }
            return agent
        }
        for agent in agents {
            if let task = agent.task { backend.statuses[task] = TaskStatusReading(status: "in_progress", assignee: agent.name) }
        }
        let saved = SwarmStore(root: self.state)
        var swarms = [SwarmRecord(id: UUID(), project: project.path, cap: 4, poolCaps: [:], filter: .allReady,
                                  state: state, agents: records, createdAt: Date())]
        if let lane {
            var second = SwarmRecord(id: UUID(), project: project.path, cap: 4, poolCaps: [:], filter: .intake(id: UUID(), tasks: []),
                                     state: state, agents: [lane.agent], createdAt: Date())
            second.lane = .branch(name: lane.ref.branch, worktree: lane.ref.worktree)
            second.laneIndex = lane.ref.index
            second.laneMade = true
            swarms.append(second)
            if let task = lane.agent.task { backend.statuses[task] = TaskStatusReading(status: "in_progress", assignee: lane.agent.agentName) }
        }
        saved.save(swarms)
        swarm = SwarmService(store: saved, backend: backend, launcher: FakeSwarmAgentLauncher(log: SwarmCallLog()),
                             spawner: nil, host: store, registry: store.routingCapabilities, clock: nil)
        swarm.dependencies = SwarmDependencies(makeRouter: { FakeRouter() }, kinds: FakeKindRegistry(),
                                               allocator: FakePoolAllocator(), capacity: FakeCapacityReader())
        store.useSwarmService(swarm)
        store.restoreSwarmsIfPresent()
        await swarm.settle()
        await store.lockService.settle()
        if listening { try await harness.service.startLocal(at: URL(fileURLWithPath: files.socket)) }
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

    /// The checkouts the app last said a swarm is live in.
    var live: [String]? {
        guard let data = try? Data(contentsOf: files.liveFile) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["checkouts"] as? [String]
    }

    func cli(_ arguments: String..., as session: UUID?, stdin: String = "", thread: UUID? = nil) async throws -> LockCLIRig.Run {
        var environment = ["FLIGHT_DECK_CONTROL_SOCKET": files.socket]
        environment["CODEX_THREAD_ID"] = thread?.uuidString.lowercased()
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
    /// An agent with no task is only ever refused.
    func testOnlyAHeldTaskInALiveSwarmLocks() async throws {
        try await rig.start([(a, "CopperDuck", "fx-1"), (b, "BlueLake", nil)])
        let held = await rig.edit("a.txt", as: a)
        XCTAssertEqual(held?.status, "ok")
        let idle = await rig.edit("a.txt", as: b)
        XCTAssertEqual(idle?.status, "held")
        let free = await rig.edit("b.txt", as: b)
        XCTAssertEqual(free?.status, "ok")
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).map(\.pattern), ["a.txt"])
        rig.preferences.setProjectSettings(rig.project.path, ProjectSettings(flywheelEnabled: nil))
        for session in [a!, b!] {
            let off = await rig.edit("b.txt", as: session)
            XCTAssertEqual(off?.status, "unmanaged")
        }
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

    /// A silent agent's task went back. Until its swarm stops it may wake and edit, so it is refused
    /// what others hold, over the same socket, and takes nothing.
    func testAnAgentWhoseTaskWasReturnedIsStillRefused() async throws {
        rig.returned = [b]
        try await rig.start([(a, "CopperDuck", "fx-1"), (b, "BlueLake", nil)])
        _ = await rig.edit("a.txt", as: a)
        let edit = await rig.edit("a.txt", as: b)
        let commit = await rig.ask("check", ["a.txt"], caller: rig.token(b), checkout: rig.project.path)
        let free = await rig.edit("b.txt", as: b)
        XCTAssertEqual([edit?.status, commit?.status, free?.status], ["held", "held", "ok"])
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).map(\.pattern), ["a.txt"])

        _ = await rig.swarm.turnOff(project: rig.project.path) // the swarm alone: the project is still on
        let after = await rig.edit("a.txt", as: b)
        XCTAssertEqual(after?.status, "unmanaged")
    }

    /// One path is two files in two checkouts. After a restart both are ready before the first edit, and the
    /// commit check is told of both.
    func testAnAgentOfALaneLocksInItsOwnCheckout() async throws {
        let ref = LaneRef(branch: "fc/history-1a2b3c4d", worktree: rig.files.root.path + "/repo.fc/history-1a2b3c4d", index: 1)
        try rig.files.git("worktree", "add", "-q", "-b", ref.branch, ref.worktree)
        let agent = SwarmAgentRecord(session: b, agentName: "BlueLake", block: SwarmFixtures.block(), lease: nil, task: "fx-2",
                                     state: .working, stateSince: Date())
        try await rig.start([(a, "CopperDuck", "fx-1")], lane: (agent, ref))
        let main = await rig.edit("a.txt", as: a)
        XCTAssertEqual(main?.status, "ok")
        let locks = rig.store.lockService
        func edit(_ path: String) async -> WireLockReply {
            await locks.handle(WireLockRequest(op: WireLockRequest.Op.edit, paths: [path]), caller: .session(b))
        }
        let own = await edit(ref.worktree + "/a.txt")
        XCTAssertEqual(own.status, "ok", own.text ?? "")
        XCTAssertEqual(locks.held(project: rig.project.path).map(\.pattern), ["a.txt", "a.txt"], "one lock in each checkout")
        let other = await edit(rig.project.path + "/a.txt")
        XCTAssertEqual(other.status, "held")
        XCTAssertEqual(Set(rig.live ?? []), Set([rig.project.path, ref.worktree].compactMap(CheckoutPath.real)))
        XCTAssertEqual(rig.store.liveLane(b, rig.project.path), ref)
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

    /// The command after "Ask" in a refusal, as a shell passes it on.
    private func ask(_ text: String?) throws -> [String] {
        let line = try XCTUnwrap(text?.components(separatedBy: "\n").first { $0.hasPrefix("- Ask ") }, text ?? "no refusal")
        let command = try XCTUnwrap(line.range(of: "flightdeck ").map { String(line[$0.lowerBound...]) })
        let sh = Process(), out = Pipe()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "flightdeck() { printf '%s\\0' \"$@\"; }\n" + command]
        sh.standardOutput = out
        try sh.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        sh.waitUntilExit()
        return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The way out of a refusal, sent by the app's own peer messaging: it reaches the holder's tab,
    /// whatever that tab is called.
    func testTheCommandInARefusalReachesTheHolder() async throws {
        let store = rig.store, spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let renamed = rig.tab("GreenElk").id, hand = rig.tab("RedFox").id
        store.rename(a, to: "CopperDuck")         // as the swarm names its own tabs
        store.rename(renamed, to: "Login page")   // as a person may
        XCTAssertEqual([a!, renamed, hand].map { store.session(for: $0)?.title == store.session(for: $0)?.flywheelIdentity?.agentName },
                       [true, false, false])
        try await rig.start([(a, "CopperDuck", "fx-1"), (b, "BlueLake", "fx-2"), (renamed, "GreenElk", "fx-3")])

        let helper = URL(fileURLWithPath: LockCLIRig.cli).deletingLastPathComponent().appendingPathComponent("flightdeck-peer")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path), helper.path)
        let peers = PeerMessagingService(store: store, preferences: rig.preferences, executable: helper,
                                         stateDirectory: rig.state.appendingPathComponent("peers"))
        defer { peers.stop() }
        for tab in [a!, b!, renamed, hand] { _ = try await peers.request(.init(operation: "receive"), caller: .session(tab)) }

        _ = await rig.edit("a.txt", as: a)
        _ = await rig.edit("b.txt", as: renamed)
        let added = await rig.ask("add", ["c.txt"], caller: rig.token(hand))
        XCTAssertEqual(added?.locks.map(\.agent), ["RedFox"])
        for (file, holder, name) in [("a.txt", a!, "CopperDuck"), ("b.txt", renamed, "GreenElk"), ("c.txt", hand, "RedFox")] {
            let edit = await rig.edit(file, as: b)
            let commit = await rig.ask("check", [file], caller: rig.token(b), checkout: rig.project.path)
            for reply in [edit, commit] {
                XCTAssertTrue(reply?.text?.contains("- Ask \(name): ") == true, reply?.text ?? "nil")
                let command = try ask(reply?.text)
                XCTAssertEqual(command.prefix(2), ["peer", "send"])
                do {
                    let sent = try await peers.request(.init(operation: "send", target: command[2], message: UUID().uuidString), caller: .session(b))
                    let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
                    XCTAssertEqual(result["status"] as? String, "sent", sent)
                    XCTAssertEqual(result["to"] as? String, peers.endpointAddress(for: holder), name)
                } catch {
                    XCTFail("\(name): \(error)")
                }
            }
        }

        store.closeSession(hand, recordingHistory: false)
        let closed = await rig.edit("c.txt", as: b)
        XCTAssertEqual(closed?.status, "held")
        XCTAssertEqual(closed?.text?.contains("peer send"), false, closed?.text ?? "nil")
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

    /// codex runs every tab's commands in one process, under the token of whichever tab started it. A
    /// thread no tab has is the user's own, or an agent's that has left its thread: nobody's here.
    func testACodexThreadNoTabHasIsNobodyNotTheTabThatStartedCodex() async throws {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: ScriptedCodex()), rolloutExists: { _ in true })
        adapter.sharedSocketPath = "/tmp/codex.sock"
        // Preferences' own account, not nil: an override nothing finds would start the real codex.
        let account = try XCTUnwrap(rig.preferences.account(for: .codex, project: rig.project.path)?.id)
        for key in [account, nil] { rig.store.overrideAdapter(adapter, for: .codex, account: key) }
        let codex = try await rig.store.createSession(agent: .codex, in: rig.project.path, selecting: false).get()
        let name = try XCTUnwrap(rig.store.session(for: codex)?.flywheelIdentity?.agentName)
        try await rig.start([(a, "CopperDuck", "fx-1"), (codex, name, "fx-2")])
        _ = await rig.edit("a.txt", as: a)
        _ = await rig.edit("b.txt", as: codex)
        try rig.files.write("a.txt", "2\n")
        try rig.files.write("b.txt", "2\n")
        try rig.files.git("add", "a.txt")
        let own = UUID(), tab = try XCTUnwrap(UUID(uuidString: ScriptedCodex.thread))
        let project = rig.project.path
        func held() -> [String] { rig.store.lockService.held(project: project).map(\.pattern).sorted() }
        func commit(_ session: UUID, _ thread: UUID?) async throws -> Int32 {
            try await rig.cli("lock", "check", "--staged", as: session, thread: thread).status
        }

        let agents = try await commit(codex, tab)
        XCTAssertEqual(agents, 1, "the agent's own thread")
        let users = try await commit(codex, own)
        XCTAssertEqual(users, 0, "a thread of the user's own is not the agent")
        let release = try await rig.cli("lock", "release", "--all", as: codex, thread: own)
        XCTAssertNotEqual(release.status, 0)
        XCTAssertEqual(held(), ["a.txt", "b.txt"], "nor frees what the agent holds")

        // A live tab of another agent is itself, whatever thread is named.
        let claude = try await commit(a, own)
        XCTAssertEqual(claude, 0, "it holds the file")
        let add = try await rig.cli("lock", "add", "b.txt", as: a, thread: own)
        XCTAssertTrue(add.stderr.contains("b.txt is being edited by \(name)"), add.stderr)

        // Reconnecting to codex, or just launched: whether it is shared is not known.
        adapter.sharedSocketPath = nil
        for key in [account, nil] { rig.store.overrideAdapter(adapter, for: .codex, account: key) }
        let unknown = try await commit(codex, own)
        XCTAssertEqual(unknown, 0, "not known is nobody")
        let freed = try await rig.cli("lock", "release", "--all", as: codex, thread: own)
        XCTAssertNotEqual(freed.status, 0)
        XCTAssertEqual(held(), ["a.txt", "b.txt"])

        // codex that shares no process is only ever its own tab.
        adapter.isStandalone = true
        for key in [account, nil] { rig.store.overrideAdapter(adapter, for: .codex, account: key) }
        let alone = try await commit(codex, own)
        XCTAssertEqual(alone, 1)
        adapter.isStandalone = false
        adapter.sharedSocketPath = "/tmp/codex.sock"
        for key in [account, nil] { rig.store.overrideAdapter(adapter, for: .codex, account: key) }

        // The tab that started codex was closed; its agent is still in the swarm for a while.
        rig.store.closeSession(codex)
        XCTAssertNotNil(rig.swarm.agentRecord(codex)?.1.task)
        let gone = try await commit(codex, own)
        XCTAssertEqual(gone, 0)
        XCTAssertEqual(held(), ["a.txt", "b.txt"])
    }

    /// Connected to codex or not, a tab's saved thread says whose it is. The app may be only just
    /// launched, or its one try at connecting may have failed.
    func testAPinnedCodexThreadIsItsTabsWithNoConnectionToCodex() async throws {
        let adapter = CodexAdapter(rpc: CodexRPC(transport: ScriptedCodex()), rolloutExists: { _ in true })
        // Preferences' own account, not nil: an override nothing finds would start the real codex.
        let account = try XCTUnwrap(rig.preferences.account(for: .codex, project: rig.project.path)?.id)
        for key in [account, nil] { rig.store.overrideAdapter(adapter, for: .codex, account: key) }
        func open() async throws -> UUID { try await rig.store.createSession(agent: .codex, in: rig.project.path, selecting: false).get() }
        let codex = try await open()
        let name = try XCTUnwrap(rig.store.session(for: codex)?.flywheelIdentity?.agentName)
        try await rig.start([(a, "CopperDuck", "fx-1"), (codex, name, "fx-2")])
        let project = rig.project.path, tab = try XCTUnwrap(UUID(uuidString: ScriptedCodex.thread))
        func held() -> [String] { rig.store.lockService.held(project: project).map { "\($0.pattern) \($0.holder)" }.sorted() }
        func hook(_ file: String, _ thread: UUID) async throws -> Int32 {
            let patch = #"{"session_id":"\#(thread.uuidString.lowercased())","cwd":"\#(project)","tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: \#(file)\n@@\n-1\n+2\n*** End Patch"}}"#
            return try await rig.cli("lock", "edit-hook", "--agent", "codex", as: nil, stdin: patch).status
        }

        let granted = try await hook("b.txt", tab)
        XCTAssertEqual(granted, 0)
        XCTAssertEqual(held(), ["b.txt \(name)"])
        let second = await rig.edit("b.txt", as: a)
        XCTAssertEqual(second?.status, "held")
        _ = await rig.edit("a.txt", as: a)
        let denied = try await hook("a.txt", tab)
        XCTAssertEqual(denied, 2)

        // Its commit and its own releases, under the token of whichever tab started codex, or of none.
        try rig.files.write("a.txt", "2\n")
        try rig.files.git("add", "a.txt")
        for token in [codex, UUID(), nil] {
            let commit = try await rig.cli("lock", "check", "--staged", as: token, thread: tab)
            XCTAssertEqual(commit.status, 1, "\(String(describing: token))")
        }
        let release = try await rig.cli("lock", "release", "--all", as: nil, thread: tab)
        XCTAssertEqual(release.stdout, "Released b.txt.\n", release.stderr)
        XCTAssertEqual(held(), ["a.txt CopperDuck"], "only its own")

        // A thread no tab has, still nobody's.
        let stranger = try await hook("a.txt", UUID())
        XCTAssertEqual(stranger, 0)

        // A live Claude tab is itself, though it names the thread.
        let claude = try await rig.cli("lock", "check", "--staged", as: a, thread: tab)
        XCTAssertEqual(claude.status, 0, "it holds the file")

        // Two tabs on one thread: whose is it?
        let twin = try await open()
        let either = try await hook("a.txt", tab)
        XCTAssertEqual(either, 0)
        rig.store.closeSession(twin)
        let again = try await hook("a.txt", tab)
        XCTAssertEqual(again, 2)

        rig.store.closeSession(codex)
        let closed = try await hook("a.txt", tab)
        XCTAssertEqual(closed, 0, "a closed tab's thread is nobody's")
    }

    /// The process codex's tabs share may carry no token at all, which is how a person's own shell looks,
    /// and that may release anyone's locks. A shell names no thread.
    func testACodexThreadNoTabHasIsNotAPersonsShell() async throws {
        try await startBoth()
        _ = await rig.edit("a.txt", as: a)
        try rig.files.write("a.txt", "2\n")
        try rig.files.git("add", "a.txt")
        let project = rig.project.path, own = UUID()
        func held() -> [String] { rig.store.lockService.held(project: project).map(\.pattern) }

        for arguments in [["--all"], ["a.txt"]] {
            let release = try await rig.files.flightdeck(["lock", "release"] + arguments, cwd: rig.project, environment: [
                "FLIGHT_DECK_CONTROL_SOCKET": rig.files.socket, "CODEX_THREAD_ID": own.uuidString])
            XCTAssertNotEqual(release.status, 0, "\(arguments)")
            XCTAssertEqual(held(), ["a.txt"], "\(arguments)")
        }
        let add = try await rig.cli("lock", "add", "b.txt", as: nil, thread: own)
        XCTAssertNotEqual(add.status, 0)
        XCTAssertEqual(held(), ["a.txt"])

        // Its work goes on, and it may look.
        let commit = try await rig.cli("lock", "check", "--staged", as: nil, thread: own)
        XCTAssertEqual(commit.status, 0)
        let edit = await rig.ask("edit", ["a.txt"], caller: "#codex-thread=\(own.uuidString.lowercased())")
        XCTAssertEqual(edit?.status, "unmanaged")
        let list = try await rig.cli("lock", "list", "--json", as: nil, thread: own)
        XCTAssertTrue(list.stdout.contains("CopperDuck"), list.stdout)
        let why = try await rig.cli("lock", "why", "a.txt", as: nil, thread: own)
        XCTAssertEqual(why.stdout, "a.txt is being edited by CopperDuck (task fx-1).\n")

        let person = try await rig.cli("lock", "release", "--all", as: nil)
        XCTAssertEqual(person.stdout, "Released a.txt.\n", person.stderr)
        XCTAssertEqual(held(), [])
    }

    // MARK: When the app cannot be reached

    private func commitInASwarmTab() async throws -> LockCLIRig.Run {
        try rig.files.write("a.txt", "2\n")
        try rig.files.git("add", "a.txt")
        return try await rig.files.flightdeck(["lock", "check", "--staged", "--socket", rig.files.socket], cwd: rig.project,
                                              environment: ["FLIGHT_DECK_SWARM": "1", "FLIGHT_DECK_CALLER": rig.token(b)])
    }

    private func quit() async {
        await rig.store.reapAllForQuit()
        rig.harness.service.stop()
    }

    func testTheAppSaysWhereASwarmIsLive() async throws {
        try await rig.start([(a, "CopperDuck", nil), (b, "BlueLake", nil)])
        XCTAssertNil(rig.live, "no agent has a task")
        try await rig.start([(a, "CopperDuck", "fx-1")], listening: false)
        XCTAssertEqual(rig.live, [rig.project.path])
        for record in rig.swarm.allRecords { try XCTUnwrap(rig.swarm.controller(id: record.id)).stop(reason: "stopped from the menu") }
        XCTAssertNil(rig.live, "stopped")
        try await rig.start([(a, "CopperDuck", "fx-1")], listening: false)
        XCTAssertEqual(rig.live, [rig.project.path])
        // Turned off some other way: the next sweep sees it.
        rig.preferences.setProjectSettings(rig.project.path, ProjectSettings())
        await rig.store.lockService.sweep()
        XCTAssertNil(rig.live)
    }

    func testTurnOffThenQuitAllowsTheCommit() async throws {
        try await startBoth()
        XCTAssertEqual(rig.live, [rig.project.path])
        let rig = self.rig!
        // Even if the app dies in the middle of it.
        rig.backend.onStatus = { _ in XCTAssertNil(rig.live) }
        _ = await rig.store.turnOffFlightControl(project: rig.project.path)
        XCTAssertNil(rig.live)
        await quit()
        let run = try await commitInASwarmTab()
        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertLessThan(run.seconds, 2)
    }

    func testALiveSwarmsCommitWaitsOutASwapAndIsThenRefused() async throws {
        try await startBoth()
        await quit()
        XCTAssertEqual(rig.live, [rig.project.path], "a quit leaves it")
        let run = try await commitInASwarmTab()
        XCTAssertEqual(run.status, 1)
        XCTAssertEqual(run.stderr, LockText.unreachable + "\n")
        XCTAssertGreaterThan(run.seconds, 19)
    }

    /// The app died without saying that its swarm was over.
    func testALeftoverFileRefusesOnlyWhereItSaysUntilTheNextLaunch() async throws {
        try rig.files.live()
        let refused = try await commitInASwarmTab()
        XCTAssertEqual(refused.status, 1)
        try rig.files.live(#"{"v":1,"checkouts":["/private/tmp/elsewhere"]}"#)
        let elsewhere = try await commitInASwarmTab()
        XCTAssertEqual(elsewhere.status, 0)

        try rig.files.live()
        try await rig.start([(a, "CopperDuck", "fx-1")], state: .stopped, listening: false)
        XCTAssertNil(rig.live)
        let corrected = try await commitInASwarmTab()
        XCTAssertEqual(corrected.status, 0)
    }

    func testALaunchWithNoSwarmsCorrectsALeftoverFile() async throws {
        try rig.files.live()
        rig.store.restoreSwarmsIfPresent()
        XCTAssertNil(rig.live)
        XCTAssertNil(rig.store.swarmServiceIfBuilt)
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
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.state.appendingPathComponent("locks").path))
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
        for _ in 0..<1_000 where !rig.store.lockService.isWaiting(waiter) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(rig.store.lockService.isWaiting(waiter))
        XCTAssertEqual(rig.store.lockService.held(project: rig.project.path).map(\.holder), ["CopperDuck"])
        try rig.files.git("commit", "-qm", "a", "--", "a.txt")
        let waited = try await waiting
        XCTAssertEqual(waited.status, 0, lines(waited))
        XCTAssertEqual(waited.stdout, "a.txt is yours to edit.\n")
        XCTAssertFalse(rig.store.lockService.isWaiting(waiter))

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
