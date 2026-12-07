import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// The keeper takes tasks from agents, so most of these pin when it must NOT.
@MainActor
final class LeaseKeeperTests: XCTestCase {
    /// A keeper over scripted readings and a settable clock.
    @MainActor
    private final class Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lease-keeper-\(UUID().uuidString)")
        var now = SwarmFixtures.at
        var leases: [LeaseKeeper.Leased] = []
        var readings: [UUID: LeaseReading] = [:]
        var nudged: [String] = []
        var alerted: [String] = []
        var reclaimed: [String] = []
        /// Runs inside `reclaim`.
        var onReclaim: ((LeaseKeeper.Leased) -> Void)?
        /// Whether a reclaim takes the lease, as one that worked does.
        var reclaimWorks = true
        var store: LeaseStore { LeaseStore(root: root) }

        @discardableResult
        func lease(_ task: String = "t1", agent: String = "BlueLake") -> LeaseKeeper.Leased {
            let made = LeaseKeeper.Leased(session: UUID(), swarm: UUID(), project: "/p", task: task, agentName: agent)
            leases.append(made)
            readings[made.session] = Self.silent
            return made
        }

        func keeper() -> LeaseKeeper {
            LeaseKeeper(
                inputs: .init(leased: { [unowned self] in self.leases },
                              reading: { [unowned self] in self.readings[$0.session] ?? Rig.silent },
                              nudge: { [unowned self] in self.nudged.append($0.task) },
                              alert: { [unowned self] lease, why in self.alerted.append("\(lease.agentName): \(why)") },
                              reclaim: { [unowned self] lease, why in
                                  self.reclaimed.append("\(lease.task): \(why)")
                                  self.onReclaim?(lease)
                                  if self.reclaimWorks { self.leases.removeAll { $0 == lease } }
                              }),
                store: store, clock: nil, now: { [unowned self] in self.now })
        }

        /// Ticks every 20 seconds for `seconds`.
        func run(_ keeper: LeaseKeeper, _ seconds: TimeInterval) async {
            for _ in 0..<Int(seconds / LeaseKeeper.period) {
                now += LeaseKeeper.period
                await keeper.tick()
            }
        }

        /// A keeper past its warm-up.
        func warm() async -> LeaseKeeper {
            let made = keeper()
            await made.tick()
            await run(made, LeaseKeeper.warmUp)
            return made
        }

        var quiet: Bool { nudged.isEmpty && alerted.isEmpty && reclaimed.isEmpty }

        static let silent = LeaseReading(tabExists: true, processDead: false, working: false, atDialog: false, exempt: false, transcriptAt: nil)
        static let working = LeaseReading(tabExists: true, processDead: false, working: true, atDialog: false, exempt: false, transcriptAt: nil)
        static let dead = LeaseReading(tabExists: true, processDead: true, working: false, atDialog: false, exempt: false, transcriptAt: nil)
        static let noTab = LeaseReading(tabExists: false, processDead: false, working: false, atDialog: false, exempt: false, transcriptAt: nil)
    }

    // MARK: The ladder

    func testTheLadderNudgesAlertsAndReclaimsOnce() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        await r.run(k, 880)
        XCTAssertTrue(r.quiet)
        await r.run(k, 20)
        XCTAssertEqual(r.nudged, ["t1"], "15 minutes")
        XCTAssertEqual(k.health(lease.session), .live)
        await r.run(k, 880)
        XCTAssertEqual(r.alerted, [])
        await r.run(k, 20)
        XCTAssertEqual(r.alerted, ["BlueLake: silent for 30 minutes"])
        XCTAssertEqual(k.health(lease.session), .stalled("silent for 30 minutes"))
        await r.run(k, 1_780)
        XCTAssertEqual(r.reclaimed, [])
        await r.run(k, 20)
        XCTAssertEqual(r.reclaimed, ["t1: silent for 60 minutes"])
        await r.run(k, 3_600)
        XCTAssertEqual(r.nudged, ["t1"])
        XCTAssertEqual(r.alerted.count, 1)
        XCTAssertEqual(r.reclaimed.count, 1)
        XCTAssertEqual(k.health(lease.session), .live, "it holds no task any more")
    }

    /// The swarm could not return it (br did not answer): it is asked again, and told once.
    func testAReclaimThatDidNotHappenIsTriedAgain() async {
        let r = Rig()
        r.lease()
        r.reclaimWorks = false
        let k = await r.warm()
        await r.run(k, 3_640)
        XCTAssertEqual(r.reclaimed.count, 3)
        XCTAssertEqual(r.alerted.count, 1)
    }

    func testASecondStallAlertsAgain() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        await r.run(k, 1_800)
        r.readings[lease.session] = Rig.working
        await r.run(k, 20)
        XCTAssertEqual(k.health(lease.session), .live)
        r.readings[lease.session] = Rig.silent
        await r.run(k, 1_800)
        XCTAssertEqual(r.alerted.count, 2)
    }

    func testANewTaskStartsItsOwnClock() async {
        let r = Rig()
        var lease = r.lease()
        let k = await r.warm()
        await r.run(k, 3_500)
        lease.task = "t2"
        r.leases = [lease]
        await r.run(k, 880)
        XCTAssertEqual(r.reclaimed, [])
        XCTAssertEqual(k.health(lease.session), .live)
    }

    /// The keeper ticks on the app's clock, at most every 20 seconds.
    func testTheClockTicksEvery20Seconds() async {
        let r = Rig()
        var reads = 0
        let k = LeaseKeeper(inputs: .init(leased: { reads += 1; return [] }, reading: { _ in Rig.silent }, nudge: { _ in },
                                          alert: { _, _ in }, reclaim: { _, _ in }),
                            store: r.store, clock: nil, now: { r.now })
        func beat(after seconds: TimeInterval) async {
            r.now += seconds
            k.clockTick()
            for _ in 0..<5 { await Task.yield() }
        }
        await beat(after: 0)
        XCTAssertEqual(reads, 1)
        await beat(after: 19)
        XCTAssertEqual(reads, 1)
        await beat(after: 1)
        XCTAssertEqual(reads, 2)
        await beat(after: -3_600)
        XCTAssertEqual(reads, 3, "a clock set back does not stop it")
    }

    // MARK: Leaving a healthy agent alone

    func testARestartOrASleepingMacExpiresNobody() async {
        let r = Rig()
        let lease = r.lease()
        var entry = LeaseEntry(task: "t1")
        entry.state.silent = 3_500
        entry.stalled = "silent for 30 minutes"
        entry.alerted = true
        r.store.save([lease.session: entry])

        // A relaunch eight hours later.
        r.now += 8 * 3_600
        var k = r.keeper()
        XCTAssertEqual(k.health(lease.session), .stalled("silent for 30 minutes"), "a relaunch does not hide the stall")
        await k.tick()
        await r.run(k, 120)
        XCTAssertTrue(r.quiet, "nothing is counted in the warm-up, and the stall was already alerted")
        await r.run(k, 80)
        XCTAssertTrue(r.quiet)
        await r.run(k, 20)
        XCTAssertEqual(r.reclaimed, ["t1: silent for 60 minutes"])

        // A Mac that slept for eight hours, with no relaunch.
        r.reclaimed = []
        r.leases = [lease]
        r.store.save([lease.session: entry])
        k = r.keeper()
        await k.tick()
        await r.run(k, 120)
        r.now += 8 * 3_600
        await k.tick()
        XCTAssertEqual(r.reclaimed, [], "the gap counts one minute")
        await r.run(k, 20)
        XCTAssertEqual(r.reclaimed, [])
        await r.run(k, 20)
        XCTAssertEqual(r.reclaimed, ["t1: silent for 60 minutes"])
    }

    /// `.iso8601` would drop the fraction, so every relaunch would look like output.
    func testARestoredTranscriptDateIsNotOutput() async {
        let r = Rig()
        let lease = r.lease()
        var reading = Rig.silent
        reading.transcriptAt = Date(timeIntervalSinceReferenceDate: 811_111_111.123_456_7)
        r.readings[lease.session] = reading
        var k = await r.warm()
        await r.run(k, 1_800)
        XCTAssertEqual(r.store.load()[lease.session]?.state.transcriptAt, reading.transcriptAt)
        let counted = r.store.load()[lease.session]?.state.silent ?? 0
        XCTAssertEqual(r.alerted.count, 1)

        k = await r.warm()
        await r.run(k, 60)
        XCTAssertEqual(r.store.load()[lease.session]?.state.silent, counted + 60, "the silence goes on")
        XCTAssertEqual(r.alerted.count, 1, "one stall, one alert, whatever the relaunches")
    }

    func testTranscriptGrowthWhileTheAppWasDownIsOutput() async {
        let r = Rig()
        let lease = r.lease()
        var entry = LeaseEntry(task: "t1")
        entry.state.silent = 3_590
        entry.state.transcriptAt = SwarmFixtures.at
        r.store.save([lease.session: entry])
        var reading = Rig.silent
        reading.transcriptAt = SwarmFixtures.at + 5
        r.readings[lease.session] = reading
        let k = await r.warm()
        await r.run(k, 800)
        XCTAssertTrue(r.quiet)
    }

    /// A stalled agent puts its intake in the person's attention, which the phone announces, so
    /// the grace must not show Stalled either.
    func testTheGraceOfAClosedTabOrAnEndedProcessTellsNobody() async {
        for bad in [Rig.dead, Rig.noTab] {
            let r = Rig()
            let lease = r.lease()
            let k = await r.warm()
            r.readings[lease.session] = bad
            await r.run(k, 100)
            XCTAssertTrue(r.quiet)
            XCTAssertEqual(k.health(lease.session), .live)
            r.readings[lease.session] = Rig.silent
            await r.run(k, 20)
            r.readings[lease.session] = bad
            await r.run(k, 100)
            XCTAssertTrue(r.quiet, "one good reading starts the grace again")
        }
    }

    func testAnEndedProcessIsAlertedAndReclaimedAfterTheGrace() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        r.readings[lease.session] = Rig.dead
        await r.run(k, 120)
        XCTAssertEqual(r.alerted, ["BlueLake: its process ended"])
        XCTAssertEqual(r.reclaimed, ["t1: its process ended"])
    }

    /// A stall already showing is not hidden, or alerted again, by a bad reading.
    func testABadReadingDoesNotRepeatAStallsAlert() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        await r.run(k, 1_800)
        r.readings[lease.session] = Rig.dead
        await r.run(k, 20)
        XCTAssertEqual(k.health(lease.session), .stalled("silent for 30 minutes"))
        r.readings[lease.session] = Rig.silent
        await r.run(k, 20)
        XCTAssertEqual(r.alerted.count, 1)
    }

    /// Returning one task waits on br; the next agent may start working meanwhile.
    func testAnAgentThatStartsWorkingInBetweenKeepsItsTask() async {
        let r = Rig()
        let first = r.lease("t1")
        let second = r.lease("t2", agent: "RedFox")
        r.onReclaim = { [unowned r] _ in r.readings[second.session] = Rig.working }
        let k = await r.warm()
        await r.run(k, 3_600)
        XCTAssertEqual(r.reclaimed, ["t1: silent for 60 minutes"])
        XCTAssertFalse(k.isDue(first), "it holds no lease any more")
        XCTAssertFalse(k.isDue(second))
        await r.run(k, 20)
        XCTAssertEqual(k.health(second.session), .live)
    }

    func testIsDueChangesNothing() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        await r.run(k, 3_580)
        for _ in 0..<10 { XCTAssertFalse(k.isDue(lease)) }
        XCTAssertEqual(r.reclaimed, [])
        await r.run(k, 20)
        XCTAssertEqual(r.reclaimed.count, 1)
    }

    // MARK: The file

    func testSavesOnAChangeElseEveryMinute() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        func saved() -> TimeInterval? { r.store.load()[lease.session]?.state.silent }
        XCTAssertEqual(saved(), 0, "the first verdict")
        await r.run(k, 40)
        XCTAssertEqual(saved(), 0)
        await r.run(k, 20)
        XCTAssertEqual(saved(), 60)
        await r.run(k, 820)
        XCTAssertEqual(saved(), 840)
        await r.run(k, 20)
        XCTAssertEqual(saved(), 900, "the nudge")
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 1)
    }

    func testAFileThatDoesNotDecodeIsMovedAside() throws {
        for (text, tag) in [("not json", "corrupt"), (#"{"v":2,"leases":{}}"#, "v2")] {
            let r = Rig()
            try FileManager.default.createDirectory(at: r.root, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: r.store.fileURL)
            XCTAssertEqual(r.store.load(), [:])
            let names = try FileManager.default.contentsOfDirectory(atPath: r.root.path)
            XCTAssertEqual(names.count, 1)
            XCTAssertTrue(names[0].hasPrefix("leases.json.\(tag)-"), names[0])
        }
    }

    // MARK: Who holds a lease

    func testARunReadyTasksAgentIsLeasedAndAStoppedSwarmsIsNot() {
        let rig = SwarmRig()
        let working = rig.agent("BlueLake", state: .working, task: "t1")
        let idle = rig.agent("RedFox", state: .idle, task: "t2")
        let starting = rig.agent("GreenElm", state: .starting, task: "t3")
        let ready = rig.record(filter: .allReady, state: .paused, agents: [working, idle, starting])
        let stopped = rig.record(state: .stopped, agents: [rig.agent("GrayOwl", state: .working, task: "t4")])
        XCTAssertEqual(LeaseKeeper.leased(in: [ready, stopped]),
                       [.init(session: working.session, swarm: ready.id, project: SwarmFixtures.project, task: "t1", agentName: "BlueLake")])
    }

    // MARK: The app's readings

    /// One agent working on `fx-valid` in a real store, and the lease it holds.
    private func launched() async throws -> (L3IntegrationRig, LeaseKeeper.Leased) {
        let rig = try L3IntegrationRig.standard()
        rig.feed(account: "Work", utilization: 0.30)
        rig.feed(account: "Personal", utilization: 0.10)
        try await rig.launch(cap: 1)
        let lease = try XCTUnwrap(LeaseKeeper.leased(in: rig.swarm.allRecords).first)
        XCTAssertEqual(lease.task, "fx-valid")
        rig.swarm.transcriptURL = { [unowned rig] _ in rig.root.appendingPathComponent("transcript.jsonl") }
        try Data("{}\n".utf8).write(to: rig.root.appendingPathComponent("transcript.jsonl"))
        return (rig, lease)
    }

    private func makeReader(_ rig: L3IntegrationRig) -> LeaseReader {
        LeaseReader(swarm: rig.swarm, store: rig.store, usage: rig.usage, now: { [clock = rig.clock] in clock.now })
    }

    func testAClaudeNeverSeenAliveIsNotDead() async throws {
        let (rig, lease) = try await launched()
        let ref = SessionRef(id: lease.session, agentName: lease.agentName)
        rig.clearStatus(ref)
        let reader = makeReader(rig)
        XCTAssertFalse(reader.reading(lease).processDead)
        rig.markIdle(ref)
        XCTAssertFalse(reader.reading(lease).processDead)
        rig.clearStatus(ref)
        XCTAssertTrue(reader.reading(lease).processDead, "seen alive, and now gone")
        XCTAssertTrue(reader.reading(lease).tabExists)
        XCTAssertFalse(makeReader(rig).reading(lease).processDead, "the next run of the app has not seen it")
    }

    func testAReadingOfAWorkingAWaitingAndAnIdleAgent() async throws {
        let (rig, lease) = try await launched()
        let reader = makeReader(rig)
        let busy = reader.reading(lease)
        XCTAssertTrue(busy.working)
        XCTAssertNotNil(busy.transcriptAt)
        rig.store.applyRegistryForTesting([lease.session: SessionStatus(activity: .waiting)])
        XCTAssertTrue(reader.reading(lease).atDialog)
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        XCTAssertEqual(reader.reading(lease), LeaseReading(tabExists: true, processDead: false, working: false, atDialog: false,
                                                           exempt: false, transcriptAt: busy.transcriptAt))
    }

    /// Neither a status nor a transcript: nothing is known, so nothing is held against it.
    func testATabThatShowsNothingIsExempt() async throws {
        let (rig, lease) = try await launched()
        rig.clearStatus(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        XCTAssertFalse(reader.reading(lease).exempt, "its transcript still tells")
        rig.swarm.transcriptURL = { _ in nil }
        XCTAssertTrue(reader.reading(lease).exempt)
    }

    func testABlockedLimitedOrHandedOffAgentIsExempt() async throws {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        XCTAssertFalse(reader.reading(lease).exempt)

        rig.swarm.recordSignals([.blocked("which key?")], session: lease.session)
        XCTAssertTrue(reader.reading(lease).exempt, "blocked")
        rig.swarm.recordSignals([.spoke], session: lease.session)
        XCTAssertFalse(reader.reading(lease).exempt)

        rig.swarm.beginHandoff(project: lease.project, task: lease.task)
        XCTAssertTrue(reader.reading(lease).exempt, "handing off")
        rig.swarm.endAllHandoffs()
        XCTAssertFalse(reader.reading(lease).exempt)

        rig.feed(account: "Work", utilization: 0.99)
        XCTAssertTrue(reader.reading(lease).exempt, "its account is over hard")
    }

    /// With no reset time, a limit exempts for five hours from when it was first seen.
    func testARateLimitWithNoResetTimeExemptsForFiveHours() async throws {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertTrue(reader.reading(lease).exempt)
        rig.clock.advance(5 * 3_600 - 1)
        XCTAssertTrue(reader.reading(lease).exempt)
        rig.clock.advance(1)
        XCTAssertFalse(reader.reading(lease).exempt)
        rig.store.apply(.apiError(nil), to: lease.session)
        XCTAssertFalse(reader.reading(lease).exempt)
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertTrue(reader.reading(lease).exempt, "a new limit")
        rig.store.apply(.apiError(SessionAPIError(status: 529, kind: "overloaded")), to: lease.session)
        XCTAssertFalse(reader.reading(lease).exempt, "not a rate limit")
    }

    func testARateLimitExemptsUntilItsAccountResets() async throws {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        let account = try XCTUnwrap(rig.swarm.record(id: lease.swarm)?.agent(lease.session)?.lease?.account)
        rig.usage.ledger.ingest(UsageReading(account: account, windows: [UsageWindow(name: "five_hour", utilization: 1, resetsAt: rig.now + 1_800)],
                                             readAt: rig.now, source: "test", hardRejection: true))
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        rig.clock.advance(1_799)
        XCTAssertTrue(reader.reading(lease).exempt)
        rig.clock.advance(1)
        XCTAssertFalse(reader.reading(lease).exempt, "the error still shows, but the limit has reset")
    }

    /// The ledger's 15-minute guess for a refusal that named no time is not a reset time.
    func testARefusalsGuessedBackoffIsNotAResetTime() async throws {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        let account = try XCTUnwrap(rig.swarm.record(id: lease.swarm)?.agent(lease.session)?.lease?.account)
        rig.usage.ledger.ingest(UsageReading(account: account, windows: [], readAt: rig.now, source: "test", hardRejection: true))
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertTrue(reader.reading(lease).exempt)
        rig.clock.advance(3_600)
        XCTAssertTrue(reader.reading(lease).exempt)
    }

    // MARK: The whole app

    /// The real readings, notifier and controller: the agent is told, the person is told, and the
    /// task goes back with the tab left open.
    func testASilentAgentsTaskGoesBackThroughTheSwarm() async throws {
        let (rig, lease) = try await launched()
        XCTAssertNotNil(rig.swarm.leaseHealth, "the composition builds the keeper")
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        rig.brShows("fx-valid", status: "in_progress", assignee: lease.agentName)
        var sent: [String] = []
        rig.swarm.sendText = { text, _ in sent.append(text); return nil }
        let keeper = LeaseKeeper.live(swarm: rig.swarm, store: rig.store, usage: rig.usage, clock: nil, now: { [clock = rig.clock] in clock.now })
        for _ in 0..<(6 + 179) { rig.clock.advance(20); await keeper.tick() }
        XCTAssertEqual(sent, [LeaseKeeper.nudgeText(task: "fx-valid")])
        XCTAssertEqual(sent.first, "Flight Deck: you hold task fx-valid and have been quiet for 15 minutes. Carry on. If you are done, commit and run `br close fx-valid`. If you are stuck, write one line that starts with BLOCKED:.")
        XCTAssertEqual(rig.notifier.notes.filter { $0.session == lease.session }.map(\.title), ["\(lease.agentName) stopped making progress"])
        func returned() -> Bool { rig.runner.argv.contains { $0.starts(with: ["br", "update", "fx-valid", "--status", "open"]) } }
        XCTAssertFalse(returned())
        rig.clock.advance(20); await keeper.tick()
        rig.clock.advance(20); await keeper.tick()
        XCTAssertTrue(returned())
        XCTAssertEqual(rig.swarm.record(id: lease.swarm)?.agent(lease.session)?.state, .done)
        XCTAssertTrue(rig.store.sessionExists(lease.session))
    }
}
