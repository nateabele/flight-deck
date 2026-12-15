import XCTest
import IntakeKit
@testable import FlightDeck

/// From an agent's own file, or a refused edit, to a contested row: claude's transcript tail and
/// codex's rollout tail both surface a `BLOCKED:` line, the store hands signals to the swarm, and the
/// swarm relates them to the project's file locks.
@MainActor
final class OutputSignalWiringTests: XCTestCase {
    private var dir: URL!
    private let said = "BLOCKED: Sources/Foo.swift is taken"
    private let msg = "Flight Deck: Sources/*.swift is being edited by GreenFox (task t-1), who has not committed it yet."
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("signals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func append(_ record: [String: Any], to url: URL) throws {
        var data = try JSONSerialization.data(withJSONObject: record); data.append(0x0A)
        if let h = try? FileHandle(forWritingTo: url) { try h.seekToEnd(); try h.write(contentsOf: data); try h.close() }
        else { try data.write(to: url) }
    }

    func testClaudesTranscriptTailReportsABlock() throws {
        let url = dir.appendingPathComponent("t.jsonl")
        var seen: [AgentOutputSignal] = []
        let watcher = TranscriptWatcher(sessionID: UUID(), url: url, onTitle: { _ in },
                                        onSignals: { seen += $0 })
        watcher.drain()   // no file yet: the start is chosen at 0
        try append(["type": "assistant", "message": ["content": [["type": "text", "text": said]]]], to: url)
        watcher.drain()
        XCTAssertEqual(seen, [.blocked("Sources/Foo.swift is taken")])
    }

    func testCodexsRolloutTailReportsABlock() throws {
        let url = dir.appendingPathComponent("r.jsonl")
        var events: [AgentEvent] = []
        let watcher = CodexRolloutWatcher(url: url, conversationID: UUID(), onEvent: { events.append($0) })
        watcher.drain()
        try append(["type": "event_msg", "payload": ["type": "agent_message", "message": said]], to: url)
        watcher.drain()
        XCTAssertTrue(events.contains { if case .outputSignals(let s) = $0 { return s == [.blocked("Sources/Foo.swift is taken")] }; return false })
    }

    func testGroksUpdatesTailReportsABlock() throws {
        let id = UUID()
        let folder = dir.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("updates.jsonl")
        let runtime = GrokRuntime()
        var events: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: id, transcriptURL: url), for: UUID()) { events.append($0) }
        runtime.drainForTesting()
        // A real session's lines, whose one message then has the block added.
        let real = String(decoding: try GrokFixture.data("updates-plan-open.live.jsonl"), as: UTF8.self)
        let message = "I'll write a three-step plan, then exit plan mode."
        XCTAssertTrue(real.contains(message), "precondition")
        try Data(real.replacingOccurrences(of: message, with: message + "\\n" + said).utf8).write(to: url)
        runtime.drainForTesting()
        XCTAssertEqual(events.filter { if case .outputSignals = $0 { true } else { false } },
                       [.outputSignals([.blocked("Sources/Foo.swift is taken")])])
    }

    private func rigService(_ rig: SwarmRig) -> SwarmService {
        SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                     host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
    }

    func testTheStoreHandsSignalsToTheSwarmAndTheRowBecomesContested() throws {
        let rig = SwarmRig()
        let store = SessionStore(provider: nil, persistence: nil)
        let tab = store.newSession(in: URL(fileURLWithPath: SwarmFixtures.project, isDirectory: true),
                                   flywheelIdentity: FlywheelIdentity(agentName: "BlueLake", project: SwarmFixtures.project))
        var a = rig.agent("BlueLake", state: .working, task: "fx-1")
        a.session = tab.id
        rig.store.save([rig.record(state: .paused, agents: [a])])
        let service = rigService(rig)
        store.useSwarmService(service)
        // After `useSwarmService`, which points the lookup at the file locks.
        service.reservationsLookup = { _ in [HeldReservation(pattern: "Sources/*.swift", holder: "GreenFox", since: rig.now - 360, waiters: ["BlueLake"])] }
        let block = GuardBlock(file: "Sources/Foo.swift", pattern: "Sources/*.swift", holder: "GreenFox", message: msg)
        store.apply(.outputSignals([.guardBlock(block)]), to: a.session)
        XCTAssertEqual(service.signals[a.session]?.guardBlock, block)
        XCTAssertEqual(service.contest(for: a.session)?.holder, "GreenFox")
        XCTAssertEqual(service.annotation(for: a.session, now: rig.now)?.contested, true)
        XCTAssertTrue(service.headerSummary(project: SwarmFixtures.project)?.text.contains("1 contested") == true)
        let detail = try XCTUnwrap(service.assignment(for: a.session, now: rig.now))
        XCTAssertEqual(detail.contest, ["waits on Sources/Foo.swift, held by GreenFox · 6 min", "“\(msg)”"])
        service.reservationsLookup = { _ in [] }
        let free = try XCTUnwrap(service.assignment(for: a.session, now: rig.now))
        XCTAssertEqual(free.contest, [])
        XCTAssertEqual(free.lines, detail.lines, "the drawer's height does not follow it")
    }

    func testAnOrdinaryTabsSignalsAreDroppedAndNeverBuildTheService() {
        let store = SessionStore(provider: nil, persistence: nil)
        let tab = store.newSession(in: URL(fileURLWithPath: "/tmp/ordinary", isDirectory: true))
        XCTAssertNil(store.swarmServiceIfBuilt)
        store.apply(.outputSignals([.blocked("waiting on Sources/Foo.swift")]), to: tab.id)
        XCTAssertNil(store.swarmServiceIfBuilt, "a stray BLOCKED: line must not build the service")
    }

    func testAnOrdinaryTabsSignalsAreNotKeptByABuiltService() {
        let rig = SwarmRig()
        let store = SessionStore(provider: nil, persistence: nil)
        let service = rigService(rig)
        store.useSwarmService(service)
        let tab = store.newSession(in: URL(fileURLWithPath: "/tmp/ordinary", isDirectory: true))
        store.apply(.outputSignals([.blocked("waiting")]), to: tab.id)
        XCTAssertNil(service.signals[tab.id])
    }

    func testDeclaredBlockedNamesIdleAgentsThatSaidBlocked() {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        rig.host.agentsByProject[FlywheelObserveService.key(SwarmFixtures.project)] = [(a.session, "BlueLake")]
        let service = rigService(rig)
        service.recordSignals([.blocked("waiting on the API key")], session: a.session)
        XCTAssertEqual(service.declaredBlocked(project: SwarmFixtures.project), ["BlueLake"])
        rig.host.busy.insert(a.session)
        XCTAssertEqual(service.declaredBlocked(project: SwarmFixtures.project), [], "busy again: no longer blocked")
    }

    /// A refused agent tries again and again: only the first costs a redraw, a phone refresh and a
    /// reconciler pass.
    func testARetriedRefusalIsRenewedWithoutAPublish() {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let service = rigService(rig)
        var changes = 0
        service.onChange = { changes += 1 }
        let block = GuardBlock(file: "a.swift", pattern: "a.swift", holder: "GreenFox", message: msg)
        service.recordSignals([.guardBlock(block)], session: a.session)
        XCTAssertEqual(changes, 1)
        let revision = service.revision
        for _ in 0..<5 {
            rig.now += 2
            service.recordSignals([.guardBlock(block)], session: a.session)
        }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(service.revision, revision)
        XCTAssertEqual(service.signals[a.session]?.guardBlockAt, rig.now)
        var other = block
        other.file = "b.swift"
        service.recordSignals([.guardBlock(other)], session: a.session)
        XCTAssertEqual(changes, 2, "another file")
        rig.now += 2
        service.recordSignals([.guardBlock(other), .blocked("b.swift is taken")], session: a.session)
        XCTAssertEqual(changes, 3, "and news beside it")
    }

    func testTheContestsOfAProjectReadItsLocksOnce() {
        let rig = SwarmRig()
        let agents = (0..<10).map { rig.agent("Agent\($0)", state: .working, task: "fx-\($0)") }
        rig.host.agentsByProject[FlywheelObserveService.key(SwarmFixtures.project)] = agents.map { ($0.session, $0.agentName) }
        let service = rigService(rig)
        var reads = 0
        service.reservationsLookup = { _ in
            reads += 1
            return [HeldReservation(pattern: "a.swift", holder: "GreenFox", since: rig.now - 60, waiters: ["Agent3"])]
        }
        XCTAssertEqual(service.contests(project: SwarmFixtures.project).count, 0)
        XCTAssertEqual(reads, 0, "nobody was refused")
        for agent in agents {
            service.recordSignals([.guardBlock(GuardBlock(file: "a.swift", pattern: "a.swift", holder: "GreenFox", message: msg))], session: agent.session)
        }
        reads = 0
        XCTAssertEqual(service.contests(project: SwarmFixtures.project).keys.sorted(), ["Agent3"])
        XCTAssertEqual(reads, 1)
    }
}
