import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The promises Flight Deck's own file locks make, each from the agent's hook or commit to the app and
/// back (`LockEndToEndRig`). Leases run on counted time: no test waits for one.
@MainActor
final class LockEndToEndTests: XCTestCase {
    private var rig: LockEndToEndRig!

    override func setUp() async throws { rig = try await LockEndToEndRig.make() }
    override func tearDown() async throws {
        XCTAssertEqual(rig?.trapped, [], "am, or an agent's own CLI, was run")
        await rig?.remove()
        rig = nil
    }

    // MARK: Leases

    /// Its process is killed. Two minutes later its locks are gone, its task is another agent's, and that
    /// agent may edit its file. Until it is killed, a status that went missing means nothing: a long quiet
    /// build looks the same.
    func testKillingAnAgentFreesItsLocksAndItsTaskIsClaimedAgain() async throws {
        let agents = try await rig.launch("fx-1", "fx-2")
        let (a, b) = (agents[0], agents[1])
        let process = try await rig.startTerminal(a.id)
        try await rig.write("a.txt", as: a.id)
        try await rig.write("b.txt", as: b.id)
        let both = ["a.txt \(a.name)", "b.txt \(b.name)"]

        rig.show(a.id, nil)
        await rig.beats(120 + 300)
        XCTAssertEqual(rig.agent(on: "fx-1"), a, "no status for five minutes, but its process runs")
        XCTAssertEqual(rig.held, both)

        kill(process, SIGKILL)
        let gone = await rig.soon { !ProcessTree().isAlive(pid: process) }
        XCTAssertTrue(gone)
        await rig.beats(100)
        XCTAssertEqual(rig.held, both, "not before the two minutes are over")
        await rig.beats(40)
        let freed = await rig.soon { !rig.held.contains("a.txt \(a.name)") }
        XCTAssertTrue(freed, "140 counted seconds after it was killed: \(rig.held)")
        XCTAssertEqual(rig.held, ["b.txt \(b.name)"], "and nobody else's")

        await rig.pass(5)
        let next = try XCTUnwrap(rig.agent(on: "fx-1"), "nobody took it: \(rig.br.status("fx-1") ?? "?")")
        XCTAssertFalse([a.id, b.id].contains(next.id))
        XCTAssertFalse([a.name, b.name].contains(next.name))
        XCTAssertTrue(rig.br.comments.contains { $0.task == "fx-1" && $0.text.contains("its process ended") && $0.text.contains("a.txt") },
                      "the task says what may be uncommitted: \(rig.br.comments)")
        try await rig.write("a.txt", as: next.id)
        XCTAssertEqual(rig.held, ["a.txt \(next.name)", "b.txt \(b.name)"])

        // Its tab is still open, and a person may start it again.
        let late = try await rig.edit("a.txt", as: a.id)
        XCTAssertTrue(late.isRefused)
    }

    /// Silence alone takes nothing: the agent must have been given a nudge, and 45 minutes to answer it.
    func testASilentAgentLosesItsTaskOnlyAfterANudgeItWasReallyGiven() async throws {
        let a = try await rig.launch("fx-1")[0]
        try await rig.write("a.txt", as: a.id)
        // Only an agent whose words can be read is taken for silent.
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        try Data("{}\n".utf8).write(to: transcript)
        defer { try? FileManager.default.removeItem(at: transcript) }
        rig.swarm.transcriptURL = { _ in transcript }
        rig.show(a.id, .idle)
        func nudges() -> Int { rig.spy.sent.filter { $0.hasPrefix("Flight Deck: you hold task fx-1") }.count }

        // Its screen cannot be read, so nothing can be typed at it.
        rig.spy.viewportIsReadable = false
        await rig.beats(120 + 100 * 60, by: 60)
        XCTAssertEqual(nudges(), 0)
        XCTAssertEqual(rig.agent(on: "fx-1"), a, "100 minutes of silence, but it was never asked")
        XCTAssertEqual(rig.held, ["a.txt \(a.name)"])

        rig.spy.viewportIsReadable = true
        for _ in 0..<16 where nudges() == 0 { await rig.pass(60) }
        XCTAssertEqual(nudges(), 1)
        await rig.beats(44 * 60, by: 60)
        XCTAssertEqual(rig.agent(on: "fx-1"), a, "it has 45 minutes to answer")
        XCTAssertEqual(rig.held, ["a.txt \(a.name)"])
        await rig.beats(120)
        let freed = await rig.soon { rig.held.isEmpty }
        XCTAssertTrue(freed, "\(rig.held)")
        await rig.pass(5)
        let next = try XCTUnwrap(rig.agent(on: "fx-1"))
        XCTAssertNotEqual(next.id, a.id)
        try await rig.write("a.txt", as: next.id)
        XCTAssertEqual(nudges(), 1)
    }

    /// However much of its work is still uncommitted. The app learns of the close from Observe's own watch.
    func testAClosedTaskHoldsNoLocks() async throws {
        let agents = try await rig.launch("fx-1", "fx-2")
        let (a, b) = (agents[0], agents[1])
        try await rig.write("a.txt", as: a.id)
        try await rig.write("c.txt", as: a.id)
        try await rig.write("b.txt", as: b.id)
        let before = try await rig.edit("a.txt", as: b.id)
        XCTAssertTrue(before.isRefused)

        rig.br.close("fx-1")
        try rig.git.write(".beads/beads.db", "changed")
        rig.store.observeService.drain()
        let freed = await rig.soon { rig.held.count == 1 }
        XCTAssertTrue(freed)
        XCTAssertEqual(rig.held, ["b.txt \(b.name)"])
        try await rig.write("a.txt", as: b.id)
        XCTAssertEqual(rig.held, ["a.txt \(b.name)", "b.txt \(b.name)"])
    }

    // MARK: No Agent Mail

    /// Turning a project on, two named agents, their locks, a refusal, a refused commit, Contested, a
    /// release's notice, and a hand-off that carries a lock: none of it runs `am`.
    func testAFullSwarmRunWithoutAm() async throws {
        // The trap works, for what the app runs and for what an agent runs.
        for environment in [rig.shell, ProcessInfo.processInfo.environment] {
            _ = try await rig.run("/usr/bin/env", ["am", "robot", "status"], environment)
            XCTAssertEqual(rig.trapped, ["am robot status"])
            rig.clearTraps()
        }

        // Names.
        let agents = try await rig.launch("fx-1", "fx-2")
        let (a, b) = (agents[0], agents[1])
        XCTAssertNotEqual(a.name, b.name)
        for (agent, task) in [(a, "fx-1"), (b, "fx-2")] {
            XCTAssertEqual(rig.br.assignee(task), agent.name)
            XCTAssertEqual(try rig.environment(of: agent.id)["AGENT_NAME"], agent.name)
            XCTAssertEqual(try rig.environment(of: agent.id)["FLIGHT_DECK_SWARM"], "1")
            let prompt = try XCTUnwrap(rig.prompts[agent.id])
            XCTAssertTrue(prompt.contains(task), prompt)
            XCTAssertTrue(rig.spy.sent.contains(prompt), "it was typed at the tab")
        }

        // Edit locks, and Contested.
        try await rig.write("a.txt", as: a.id)
        try await rig.write("b.txt", as: b.id)
        XCTAssertEqual(rig.held, ["a.txt \(a.name)", "b.txt \(b.name)"])
        XCTAssertNil(rig.swarm.contest(for: b.id))
        let refused = try await rig.edit("a.txt", as: b.id)
        guard case .refused(let reason) = refused else { return XCTFail("not refused") }
        XCTAssertTrue(reason.hasPrefix("Flight Deck: a.txt is being edited by \(a.name) (task fx-1)"), reason)
        let contest = try XCTUnwrap(rig.swarm.contest(for: b.id))
        XCTAssertEqual([contest.holder, contest.file], [a.name, "a.txt"])
        XCTAssertNil(rig.swarm.contest(for: a.id))

        // A refused commit, and one that lands.
        let start = try await rig.head()
        let theirs = try await rig.commit("a.txt", as: b.id)
        XCTAssertNotEqual(theirs.status, 0)
        let unmoved = try await rig.head()
        XCTAssertEqual(unmoved, start)
        let own = try await rig.commit("b.txt", as: b.id)
        XCTAssertEqual(own.status, 0, own.stderr)
        let moved = try await rig.head()
        XCTAssertNotEqual(moved, start)

        // A release changed a task: its holder's own tab is told.
        var told: [(tab: UUID, text: String)] = []
        rig.store.appNotice = { told.append(($0, $1)); return true }
        let project = FlywheelObserveService.key(rig.project)
        let intakes = rig.store.intakeService
        let delivery = IntakeDelivery(runner: rig.br, inject: { _, _, _ in false },
                                      notice: { await intakes.notice(project, $0, $1) }, releaseLocks: { _ in })
        let notice = DeliveryPlanner.asNotice("Flight Deck intake changed fx-1.")
        let actions: [DeliveryAction] = [.notice(agent: a.name, bead: "fx-1", text: notice)]
        let reclaims = await delivery.reclaim(actions, project: project, intakeID: UUID())
        let warnings = await delivery.tell(actions, after: reclaims, project: project, intakeID: UUID())
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(told.map(\.tab), [a.id])
        XCTAssertEqual(told.map(\.text), [notice])
        XCTAssertFalse(rig.br.comments.contains { $0.text.contains("intake changed") }, "told, so nothing is left on the task")

        // A hand-off, with the lock.
        let next = try await rig.handOff(a, "fx-1")
        XCTAssertEqual(rig.held.filter { $0.hasPrefix("a.txt") }, ["a.txt \(next.name)"])
        XCTAssertTrue(try XCTUnwrap(rig.prompts[next.id]).contains("a.txt"), "its first prompt names the file")
        let lands = try await rig.commit("a.txt", as: next.id)
        XCTAssertEqual(lands.status, 0, lands.stderr)

        XCTAssertEqual(rig.trapped, [])
        XCTAssertFalse(rig.br.commands.isEmpty)
        XCTAssertEqual(Set(rig.br.commands.map { ($0[0] as NSString).lastPathComponent }), ["br"])
        for text in Array(rig.prompts.values) + rig.said + told.map(\.text) {
            XCTAssertNil(text.range(of: #"agent[ _-]?mail|\bam "#, options: [.regularExpression, .caseInsensitive]), text)
        }
        rig.assertNoWayAround(rig.said)
    }

    // MARK: The guard

    func testTheGuardRefusesASwarmAgentAndAllowsAHandRunTab() async throws {
        let agents = try await rig.launch("fx-1", "fx-2")
        let (a, b) = (agents[0], agents[1])
        try await rig.write("a.txt", as: a.id, "by a")
        let start = try await rig.head()

        let refused = try await rig.commit("a.txt", as: b.id)
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.stderr.hasPrefix("Flight Deck refused this commit: a.txt is being edited by \(a.name) (task fx-1)."), refused.stderr)
        XCTAssertTrue(refused.stderr.contains("flightdeck lock wait ':/a.txt'"), refused.stderr)
        rig.assertNoWayAround([refused.stderr, refused.stdout])
        let unmoved = try await rig.head()
        XCTAssertEqual(unmoved, start, "nothing was committed")
        XCTAssertTrue(rig.logged.contains { $0.hasPrefix("refused \(b.name) a commit of a.txt") }, "\(rig.logged)")
        XCTAssertFalse(rig.logged.contains { $0.hasPrefix("allowed") })

        // The very same commit, from a tab the person opened in the same project.
        let hand = try await rig.store.createSession(agent: .claude, in: rig.project, selecting: false).get()
        let environment = try rig.environment(of: hand)
        XCTAssertNil(environment["FLIGHT_DECK_SWARM"])
        XCTAssertNotNil(environment["FLIGHT_DECK_SESSION_ID"], "so the guard asks the app")
        let landed = try await rig.commit("a.txt", as: environment)
        XCTAssertEqual(landed.status, 0, landed.stderr)
        let content = try await rig.committed("a.txt")
        XCTAssertEqual(content, "by a\n")
        let name = try XCTUnwrap(rig.store.session(for: hand)?.flywheelIdentity?.agentName)
        XCTAssertTrue(rig.logged.contains("allowed \(name), not managed, a commit of a.txt (\(a.name))"), "\(rig.logged)")

        // And from a shell that is no tab at all.
        try await rig.write("a.txt", as: a.id, "by a again")
        let shell = try await rig.commit("a.txt", as: rig.shell)
        XCTAssertEqual(shell.status, 0, shell.stderr)
        let again = try await rig.committed("a.txt")
        XCTAssertEqual(again, "by a again\n")
    }

    // MARK: Freed when committed

    /// Clean twice, five seconds apart. A stash makes the file clean for a moment, and frees nothing.
    func testACommittedFileIsFreedByTwoCleanReadingsAndAStashFreesNothing() async throws {
        let agents = try await rig.launch("fx-1", "fx-2")
        let (a, b) = (agents[0], agents[1])
        try await rig.write("a.txt", as: a.id, "by a")
        func isRefused() async throws -> Bool { try await rig.edit("a.txt", as: b.id).isRefused }
        func assertRefused(_ what: String, line: UInt = #line) async throws {
            let refused = try await isRefused()
            XCTAssertTrue(refused, what, line: line)
            XCTAssertEqual(rig.held, ["a.txt \(a.name)"], what, line: line)
        }
        func git(_ arguments: String...) async throws {
            let run = try await rig.run("/usr/bin/git", arguments, rig.environment(of: a.id))
            XCTAssertEqual(run.status, 0, run.stderr)
        }
        func isClean() async throws -> Bool {
            try await rig.run("/usr/bin/git", ["status", "--porcelain", "--", "a.txt"], rig.shell).stdout.isEmpty
        }

        try await assertRefused("uncommitted")
        try await git("stash")
        let stashed = try await isClean()
        XCTAssertTrue(stashed, "precondition")
        try await assertRefused("stashed: clean once")
        rig.clock.advance(4.9)
        try await assertRefused("stashed: clean twice, too close together")
        try await git("stash", "pop")
        try await assertRefused("back, and dirty")
        rig.clock.advance(600)
        try await assertRefused("ten minutes later")

        let landed = try await rig.commit("a.txt", as: a.id)
        XCTAssertEqual(landed.status, 0, landed.stderr)
        let committed = try await isClean()
        XCTAssertTrue(committed, "precondition")
        try await assertRefused("committed: clean once")
        rig.clock.advance(4.9)
        try await assertRefused("committed: clean twice, too close together")
        rig.clock.advance(0.2)
        try await rig.write("a.txt", as: b.id, "by b")
        XCTAssertEqual(rig.held, ["a.txt \(b.name)"])
        let theirs = try await rig.commit("a.txt", as: a.id)
        XCTAssertNotEqual(theirs.status, 0, "now it is the other's")
    }

    // MARK: Hand-offs

    /// The old agent may still run. It is refused what its successor now has, in its hook and in git, and
    /// the successor is not.
    func testAHandedOffAgentStaysRefusableAndItsSuccessorIsNot() async throws {
        let agents = try await rig.launch("fx-1", "fx-2")
        let (a, b) = (agents[0], agents[1])
        try await rig.write("a.txt", as: a.id, "by a")
        try await rig.write("b.txt", as: b.id)
        let next = try await rig.handOff(a, "fx-1")
        XCTAssertEqual(rig.held, ["a.txt \(next.name)", "b.txt \(b.name)"])
        XCTAssertTrue(rig.store.sessionExists(a.id), "precondition: its tab is open")
        XCTAssertEqual(rig.swarm.agentRecord(a.id)?.1.state, .handedOff)

        let start = try await rig.head()
        for (path, holder) in [("a.txt", next), ("b.txt", b)] {
            let edit = try await rig.edit(path, as: a.id)
            guard case .refused(let reason) = edit else { XCTFail("\(path) was not refused"); continue }
            XCTAssertTrue(reason.contains("\(path) is being edited by \(holder.name)"), reason)
            let commit = try await rig.commit(path, as: a.id)
            XCTAssertNotEqual(commit.status, 0, path)
            XCTAssertTrue(commit.stderr.contains("\(path) is being edited by \(holder.name)"), commit.stderr)
        }
        let unmoved = try await rig.head()
        XCTAssertEqual(unmoved, start)
        let free = try await rig.edit("c.txt", as: a.id)
        XCTAssertEqual(free, .allowed)
        XCTAssertEqual(rig.held.count, 2, "and it takes nothing")

        let other = try await rig.edit("b.txt", as: next.id)
        XCTAssertTrue(other.isRefused, "its successor is an agent like any other")
        try await rig.write("a.txt", as: next.id, "by the next")
        let landed = try await rig.commit("a.txt", as: next.id)
        XCTAssertEqual(landed.status, 0, landed.stderr)
        rig.assertNoWayAround(rig.said)

        // Until the swarm stops.
        XCTAssertTrue(rig.swarm.stop(project: rig.project))
        let after = try await rig.commit("b.txt", as: a.id)
        XCTAssertEqual(after.status, 0, after.stderr)
    }

    // MARK: Turn Off

    private func turnOffWithLocks() async throws -> [LockEndToEndRig.Agent] {
        let agents = try await rig.launch("fx-1", "fx-2")
        try await rig.write("a.txt", as: agents[0].id)
        try await rig.write("b.txt", as: agents[1].id)
        let refused = try await rig.commit("a.txt", as: agents[1].id)
        XCTAssertNotEqual(refused.status, 0, "precondition: the guard refuses")
        let report = await rig.store.turnOffFlightControl(project: rig.project)
        XCTAssertEqual(report.locksFreed, 2)
        XCTAssertEqual(rig.held, [])
        XCTAssertEqual(rig.br.status("fx-1"), "open")
        return agents
    }

    /// Each agent's file, committed by the other, through the hooks, which Turn Off leaves in place.
    private func assertNothingIsRefused(_ agents: [LockEndToEndRig.Agent]) async throws {
        XCTAssertNotNil(rig.git.text(rig.git.gitHooks.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")))
        for (path, agent) in [("b.txt", agents[0]), ("a.txt", agents[1])] {
            let edit = try await rig.edit(path, as: agent.id)
            XCTAssertEqual(edit, .allowed)
            try rig.git.write(path, "by \(agent.name)\n")
            XCTAssertEqual(try rig.environment(of: agent.id)["FLIGHT_DECK_SWARM"], "1", "the tab still has its mark")
            let commit = try await rig.commit(path, as: agent.id)
            XCTAssertEqual(commit.status, 0, commit.stderr)
            XCTAssertLessThan(commit.seconds, 15, "and does not wait 20 s for the app")
            let content = try await rig.committed(path)
            XCTAssertEqual(content, "by \(agent.name)\n")
        }
        XCTAssertEqual(rig.held, [])
    }

    func testTurnOffFreesEverythingAndRefusesNothing() async throws {
        let agents = try await turnOffWithLocks()
        try await assertNothingIsRefused(agents)
    }

    func testTurnOffRefusesNothingWithTheAppGoneToo() async throws {
        let agents = try await turnOffWithLocks()
        await rig.quit()
        try await assertNothingIsRefused(agents)
    }

    // MARK: Codex

    /// One codex tab on each thread, on these accounts, in a swarm that gives each a task. codex itself is
    /// a script, under the very account ids the store looks for.
    private func codexTabs(_ tabs: [(thread: UUID, account: AgentAccount)]) async throws -> [LockEndToEndRig.Agent] {
        var agents: [LockEndToEndRig.Agent] = []
        for (n, tab) in tabs.enumerated() {
            runCodex(tab.thread, on: tab.account)
            let id = try await rig.store.createSession(agent: .codex, in: rig.project, account: tab.account.id, selecting: false).get()
            let session = try XCTUnwrap(rig.store.session(for: id))
            XCTAssertEqual(session.accountID, tab.account.id)
            XCTAssertEqual(session.pinnedConversationID, tab.thread)
            let name = try XCTUnwrap(session.flywheelIdentity?.agentName)
            rig.br.put("cx-\(n)", inProgress: name)
            agents.append(.init(id: id, name: name))
        }
        // A swarm on disk, as an app finds one when it starts.
        let records = agents.enumerated().map { n, agent in
            SwarmAgentRecord(session: agent.id, agentName: agent.name, block: SwarmFixtures.block(), lease: nil, task: "cx-\(n)",
                             state: .working, stateSince: rig.now)
        }
        let root = rig.box.root.appendingPathComponent("codex-swarm")
        let saved = SwarmStore(root: root)
        saved.save([SwarmRecord(id: UUID(), project: rig.project, cap: 4, poolCaps: [:], filter: .allReady, state: .running,
                                agents: records, createdAt: rig.now)])
        codexSwarm = SwarmService(store: saved, backend: BrSwarmBackend(runner: rig.br), launcher: FakeSwarmAgentLauncher(log: SwarmCallLog()),
                                  spawner: nil, host: rig.store, registry: rig.store.routingCapabilities, clock: nil)
        rig.store.useSwarmService(try XCTUnwrap(codexSwarm))
        await codexSwarm?.settle()
        await rig.store.lockService.settle()
        return agents
    }
    private var codexSwarm: SwarmService?

    private func runCodex(_ thread: UUID, on account: AgentAccount, connected: Bool = true) {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: OneThread(thread)), rolloutExists: { _ in true })
        adapter.sharedSocketPath = connected ? rig.box.root.path + "/codex.sock" : nil
        rig.store.overrideAdapter(adapter, for: .codex, account: account.id)
    }

    /// A command codex ran: the thread, and the token of whichever tab started codex, if any.
    private func codex(_ arguments: String..., thread: UUID?, token: UUID? = nil) async throws -> LockCLIRig.Run {
        var environment = rig.shell
        environment["CODEX_THREAD_ID"] = thread?.uuidString.lowercased()
        if let token {
            environment["FLIGHT_DECK_CALLER"] = ControlEnvironment.token(for: token, secret: rig.harness.service.controlSecret)
            environment["FLIGHT_DECK_SESSION_ID"] = token.uuidString
        }
        return try await rig.run(LockCLIRig.cli, ["lock"] + arguments, environment)
    }

    /// codex's edit hook, which presents only the thread.
    private func codexEdit(_ path: String, _ thread: UUID) async throws -> Int32 {
        let patch = "*** Begin Patch\n*** Update File: \(path)\n@@\n-1\n+2\n*** End Patch"
        let payload = try JSONSerialization.data(withJSONObject: ["session_id": thread.uuidString.lowercased(), "cwd": rig.project,
                                                                 "tool_name": "apply_patch", "tool_input": ["command": patch]])
        return try await rig.box.run(try XCTUnwrap(LockEndToEndRig.script), ["codex", LockCLIRig.cli, rig.box.socket], cwd: rig.git.repo,
                                     stdin: .data(payload), environment: rig.shell).status
    }

    /// A lock request's reach is that of the tab it acts for. A thread no tab has acts for nobody, though
    /// it has a full-scope tab's token or, like a person's shell, none.
    func testALockRequestsScopeIsTheScopeOfWhoItActsFor() async throws {
        let thread = UUID(), stranger = UUID()
        let agent = try await codexTabs([(thread, rig.codexOne)])[0]
        let taken = try await codexEdit("a.txt", thread)
        XCTAssertEqual(taken, 0)
        let own = ["a.txt \(agent.name)"]
        XCTAssertEqual(rig.held, own)

        // Nobody's thread.
        for token in [nil, agent.id, UUID()] {
            for arguments in [["add", "b.txt"], ["release", "a.txt"], ["release", "--all"]] {
                let run = try await codex(arguments[0], arguments[1], thread: stranger, token: token)
                let what = "\(arguments), token \(token.map { $0 == agent.id ? "the tab's" : "a closed tab's" } ?? "none")"
                XCTAssertNotEqual(run.status, 0, what)
                XCTAssertTrue(run.stderr.contains("out_of_scope"), "\(what): \(run.stderr)")
                XCTAssertEqual(rig.held, own, what)
            }
        }

        // The agent's own thread and no token, where the user has narrowed every tab to reading. Not connected
        // to codex, the app has only the tab's saved thread to know it by.
        rig.harness.service.scopeLevel = { .readOnly }
        for connected in [true, false] {
            runCodex(thread, on: rig.codexOne, connected: connected)
            for arguments in [["add", "b.txt"], ["release", "--all"]] {
                let run = try await codex(arguments[0], arguments[1], thread: thread)
                let what = "\(arguments), connected \(connected)"
                XCTAssertNotEqual(run.status, 0, what)
                XCTAssertTrue(run.stderr.contains("out_of_scope"), "\(what): \(run.stderr)")
                XCTAssertEqual(rig.held, own, what)
            }
        }
        let list = try await codex("list", thread: thread)
        XCTAssertEqual(list.status, 0, list.stderr)
        XCTAssertTrue(list.stdout.contains("a.txt"), "it may look: \(list.stdout)")
        let edit = try await codexEdit("c.txt", thread)
        XCTAssertEqual(edit, 0, "and its edits go on")

        // A person's shell is not narrowed, and neither is the agent once its scope allows it.
        rig.harness.service.scopeLevel = { .ownSession }
        let freed = try await codex("release", "c.txt", thread: thread)
        XCTAssertEqual(freed.status, 0, freed.stderr)
        XCTAssertEqual(rig.held, own)
        rig.harness.service.scopeLevel = { .readOnly }
        let person = try await codex("release", "--all", thread: nil)
        XCTAssertEqual(person.status, 0, person.stderr)
        XCTAssertEqual(rig.held, [])
    }

    /// Two accounts' codex each have a thread of the same id. The live codex tab whose token a command
    /// carries says which account it runs on, so which of the two tabs it is.
    func testALiveCodexPresenterActsOnlyForThreadsOnItsOwnAccount() async throws {
        let twin = UUID(), other = UUID()
        let tabs = try await codexTabs([(twin, rig.codexOne), (twin, rig.codexTwo), (other, rig.codexTwo)])
        let (one, two, second) = (tabs[0], tabs[1], tabs[2])
        func locked(by thread: UUID, token: UUID?, line: UInt = #line) async throws -> [String] {
            let run = try await codex("add", "stack:x", thread: thread, token: token)
            let held = rig.held
            if run.status == 0 {
                let released = try await codex("release", "--all", thread: thread, token: token)
                XCTAssertEqual(released.status, 0, released.stderr, line: line)
            } else {
                XCTAssertTrue(run.stderr.contains("out_of_scope"), run.stderr, line: line)
            }
            XCTAssertEqual(rig.held, [], line: line)
            return held
        }

        let first = try await locked(by: twin, token: one.id)
        XCTAssertEqual(first, ["stack:x \(one.name)"])
        let mine = try await locked(by: twin, token: two.id)
        XCTAssertEqual(mine, ["stack:x \(two.name)"])
        let same = try await locked(by: twin, token: second.id)
        XCTAssertEqual(same, ["stack:x \(two.name)"], "another tab on that account, whose process they share")
        let across = try await locked(by: other, token: one.id)
        XCTAssertEqual(across, [], "that thread is on the other account")
        let alone = try await locked(by: twin, token: nil)
        XCTAssertEqual(alone, [], "no token: whose is it?")
    }
}

/// codex's app-server, with one thread.
private final class OneThread: CodexTransport {
    private let thread: UUID
    var onLine: ((String) -> Void)?
    init(_ thread: UUID) { self.thread = thread }
    func send(_ line: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let id = object["id"] as? Int else { return }
        let started = #"{"thread":{"id":"\#(thread.uuidString.lowercased())","cwd":"/tmp","path":"/r/x.jsonl"}}"#
        onLine?(#"{"id":\#(id),"result":\#(object["method"] as? String == "thread/start" ? started : "{}")}"#)
    }
}

private extension ProcessTree {
    func isAlive(pid: pid_t) -> Bool { startTime(of: pid) != nil }
}
