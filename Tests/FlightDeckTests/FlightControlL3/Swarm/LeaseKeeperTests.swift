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
        /// Whether the tab takes a nudge, and whether one it took waits to be typed.
        var takesNudges = true
        var holdsNudges = false
        var queued: Set<UUID> = []
        /// Whether a queued nudge is on its way to the agent, its result not in yet.
        var sending = false
        var withdrawn = 0
        var displayAsleep = false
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
                              nudge: { [unowned self] in
                                  self.nudged.append($0.task)
                                  guard self.takesNudges else { return nil }
                                  let token = UUID()
                                  if self.holdsNudges { self.queued.insert(token) }
                                  return token
                              },
                              isQueued: { [unowned self] _, token in self.queued.contains(token) },
                              isSending: { [unowned self] _, _ in self.sending },
                              withdraw: { [unowned self] _, token in self.withdrawn += 1; self.queued.remove(token) },
                              displayAsleep: { [unowned self] in self.displayAsleep },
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
                keeper.tick()
                await keeper.settle()
            }
        }

        /// A keeper past its warm-up.
        func warm() async -> LeaseKeeper {
            let made = keeper()
            made.tick()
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
        XCTAssertEqual(k.health(lease.session), .stalled("silent for 30 minutes", alerts: true))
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
    func testTheClockTicksEvery20Seconds() {
        let r = Rig()
        var reads = 0
        let k = LeaseKeeper(inputs: .init(leased: { reads += 1; return [] }, reading: { _ in Rig.silent }, nudge: { _ in nil },
                                          alert: { _, _ in }, reclaim: { _, _ in }),
                            store: r.store, clock: nil, now: { r.now })
        func beat(after seconds: TimeInterval) {
            r.now += seconds
            k.clockTick()
        }
        beat(after: 0)
        XCTAssertEqual(reads, 1)
        beat(after: 19)
        XCTAssertEqual(reads, 1)
        beat(after: 1)
        XCTAssertEqual(reads, 2)
        beat(after: -3_600)
        XCTAssertEqual(reads, 3, "a clock set back does not stop it")
    }

    // MARK: Leaving a healthy agent alone

    func testARestartOrASleepingMacExpiresNobody() async {
        let r = Rig()
        let lease = r.lease()
        var entry = LeaseEntry(task: "t1")
        entry.state.silent = 3_500
        entry.state.nudged = true
        entry.state.nudges = 1
        entry.state.sinceNudge = 2_600
        entry.stall = .init(why: "silent for 30 minutes", alerts: true)
        entry.alerted = true
        r.store.save([lease.session: entry])

        // A relaunch eight hours later.
        r.now += 8 * 3_600
        var k = r.keeper()
        XCTAssertEqual(k.health(lease.session), .stalled("silent for 30 minutes", alerts: true), "a relaunch does not hide the stall")
        k.tick()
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
        k.tick()
        await r.run(k, 120)
        r.now += 8 * 3_600
        k.tick()
        await k.settle()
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

    /// What an agent said it is blocked on is read from its transcript when a reading asks.
    func testTheWarmUpReadsButCountsNothing() async {
        let r = Rig()
        let lease = r.lease()
        var reads = 0
        let k = LeaseKeeper(inputs: .init(leased: { r.leases }, reading: { _ in reads += 1; return Rig.silent }, nudge: { _ in nil },
                                          alert: { _, _ in }, reclaim: { _, _ in }),
                            store: r.store, clock: nil, now: { r.now })
        k.tick()
        XCTAssertEqual(reads, 1)
        await r.run(k, 100)
        XCTAssertEqual(reads, 6)
        XCTAssertNil(r.store.load()[lease.session])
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
        XCTAssertEqual(k.health(lease.session), .stalled("silent for 30 minutes", alerts: true))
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

    // MARK: The nudge (R1, I1, I2)

    /// A nudge the tab did not take costs nothing and proves nothing.
    func testARefusedNudgeIsTriedAgainAndCountsForNothing() async {
        let r = Rig()
        let lease = r.lease()
        r.takesNudges = false
        let k = await r.warm()
        await r.run(k, 2 * 3_600)
        XCTAssertGreaterThan(r.nudged.count, 100, "tried every tick")
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 0)
        XCTAssertEqual(r.reclaimed, [])
        XCTAssertEqual(r.alerted, ["BlueLake: silent for 30 minutes"], "it still shows")

        r.takesNudges = true
        await r.run(k, 20)
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 1)
        await r.run(k, 2_680)
        XCTAssertEqual(r.reclaimed, [])
        await r.run(k, 20)
        XCTAssertEqual(r.reclaimed, ["t1: silent for 60 minutes"], "45 minutes after the nudge it got")
    }

    func testAQueuedNudgeIsNotDelivered() async {
        let r = Rig()
        let lease = r.lease()
        r.holdsNudges = true
        let k = await r.warm()
        await r.run(k, 4_000)
        XCTAssertEqual(r.nudged, ["t1"], "one waits; it is not sent twice")
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 0)
        XCTAssertEqual(r.reclaimed, [])
        // It was queued at 900. Typed now, within the queue's own patience of a fresh one:
        r.queued = []
        await r.run(k, 920)
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 0, "the queue drops a prompt after 15 minutes: this one was not typed")
        XCTAssertEqual(r.nudged, ["t1", "t1"])
        r.queued = []
        k.clockTick()
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 1, "this one was, and the next beat saw it")
    }

    /// The agent has begun a turn: typed now, the nudge would land in the middle of it.
    func testANudgeStillWaitingIsTakenBackWhenTheAgentStartsWorking() async {
        let r = Rig()
        let lease = r.lease()
        r.holdsNudges = true
        let k = await r.warm()
        await r.run(k, 900)
        XCTAssertEqual(r.queued.count, 1)
        k.checkNudges(started: UUID())
        XCTAssertEqual(r.queued.count, 1, "another tab")
        k.checkNudges(started: lease.session)
        XCTAssertEqual(r.queued.count, 0)
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges ?? 0, 0)

        await r.run(k, 880)
        XCTAssertEqual(r.queued.count, 0)
        await r.run(k, 20)
        XCTAssertEqual(r.queued.count, 1, "asked again, 15 minutes later")
        r.readings[lease.session] = Rig.working
        k.clockTick()
        XCTAssertEqual(r.queued.count, 0, "seen on the next beat too")
    }

    func testANudgeStillWaitingIsTakenBackWhenTheClaimChangesOrEnds() async {
        for ending in [0, 1] {
            let r = Rig()
            var lease = r.lease()
            r.holdsNudges = true
            let k = await r.warm()
            await r.run(k, 900)
            lease.task = "t2"
            r.leases = ending == 0 ? [] : [lease]
            k.checkNudges()
            XCTAssertEqual(r.queued.count, 0)
            XCTAssertEqual(r.withdrawn, 1)
        }
    }

    /// It wrote something without ever being seen at work: it has not been quiet for 15 minutes.
    func testANudgeStillWaitingIsTakenBackWhenTheAgentWritesSomething() async {
        let r = Rig()
        let lease = r.lease()
        r.holdsNudges = true
        let k = await r.warm()
        await r.run(k, 900)
        r.readings[lease.session]?.transcriptAt = r.now
        await r.run(k, 20)
        XCTAssertEqual(r.queued.count, 0)
    }

    /// A prompt that waits for a frozen tab wakes it, which lights the display.
    func testANudgeDoesNotWaitWhileTheDisplayIsAsleep() async {
        let r = Rig()
        r.lease()
        r.holdsNudges = true
        r.displayAsleep = true
        let k = await r.warm()
        await r.run(k, 900)
        XCTAssertEqual(r.queued.count, 1, "it has a moment to be typed at a tab that is awake")
        r.now += 4
        k.clockTick()
        XCTAssertEqual(r.queued.count, 1)
        r.now += 1
        k.clockTick()
        XCTAssertEqual(r.queued.count, 0)
    }

    /// Each try uses up one of the tab's few remembered prompt tokens, which the phone needs.
    func testAnUndeliveredNudgeIsNotTriedAgainFor15Minutes() async {
        let r = Rig()
        r.lease()
        r.holdsNudges = true
        r.displayAsleep = true
        let k = await r.warm()
        await r.run(k, 900)
        XCTAssertEqual(r.nudged.count, 1)
        await r.run(k, 880)
        XCTAssertEqual(r.nudged.count, 1)
        XCTAssertEqual(r.withdrawn, 1)
        await r.run(k, 20)
        XCTAssertEqual(r.nudged.count, 2)
        await r.run(k, 8 * 3_600)
        XCTAssertEqual(r.nudged.count, 34, "four an hour, all night")
        XCTAssertEqual(r.reclaimed, [])
    }

    /// A new claim owes nothing to the last one's tries.
    func testANewTasksFirstNudgeDoesNotWaitForTheLastTasks() async {
        let r = Rig()
        var lease = r.lease()
        r.holdsNudges = true
        let k = await r.warm()
        await r.run(k, 900)
        lease.task = "t2"
        r.leases = [lease]
        await r.run(k, 880)
        XCTAssertEqual(r.nudged, ["t1"])
        await r.run(k, 20)
        XCTAssertEqual(r.nudged, ["t1", "t2"])
    }

    // MARK: A nudge on its way (N1)

    /// Codex and OpenCode report the turn the nudge started before they answer the send.
    func testANudgeBeingSentIsNeverTakenBackAndIsCountedByItsResult() async {
        let r = Rig()
        let lease = r.lease()
        r.holdsNudges = true
        let k = await r.warm()
        await r.run(k, 900)
        r.sending = true
        k.checkNudges(started: lease.session)
        r.readings[lease.session] = Rig.working
        k.clockTick()
        r.displayAsleep = true
        await r.run(k, 60)
        XCTAssertEqual(r.withdrawn, 0)
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 0, "not delivered until its result says so")
        r.sending = false
        r.queued = []
        k.clockTick()
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges, 1)
    }

    /// The send failed: the prompt is only queued again, and the agent is at work.
    func testANudgeWhoseSendFailedIsTakenBack() async {
        let r = Rig()
        let lease = r.lease()
        r.holdsNudges = true
        let k = await r.warm()
        await r.run(k, 900)
        r.sending = true
        k.checkNudges(started: lease.session)
        r.readings[lease.session] = Rig.working
        r.sending = false
        k.clockTick()
        XCTAssertEqual(r.withdrawn, 1)
        XCTAssertEqual(r.store.load()[lease.session]?.state.nudges ?? 0, 0)
    }

    func testAnUnreachableAgentIsNotNudged() async {
        let r = Rig()
        let lease = r.lease()
        r.readings[lease.session]?.reachable = false
        let k = await r.warm()
        await r.run(k, 2 * 3_600)
        XCTAssertEqual(r.nudged, [])
        XCTAssertEqual(r.reclaimed, [])
        XCTAssertEqual(k.health(lease.session), .stalled("silent for 30 minutes", alerts: true))
    }

    // MARK: Out of usage, or its requests failing (I5)

    func testAnAgentOutOfUsageShowsStalledAndAlertsNobody() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        r.readings[lease.session]?.limited = "out of usage until 3:40 PM"
        await r.run(k, 20)
        XCTAssertEqual(k.health(lease.session), .stalled("out of usage until 3:40 PM", alerts: false))
        await r.run(k, 4 * 3_600)
        XCTAssertTrue(r.quiet)
    }

    func testFailingRequestsAlertOnceAt30Minutes() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        r.readings[lease.session]?.failing = true
        await r.run(k, 580)
        XCTAssertEqual(k.health(lease.session), .live)
        await r.run(k, 20)
        XCTAssertEqual(k.health(lease.session), .stalled("its requests keep failing", alerts: false))
        XCTAssertTrue(r.quiet)
        await r.run(k, 1_180)
        XCTAssertTrue(r.quiet)
        await r.run(k, 20)
        XCTAssertEqual(r.alerted, ["BlueLake: its requests keep failing"])
        XCTAssertEqual(k.health(lease.session), .stalled("its requests keep failing", alerts: true))
        await r.run(k, 3 * 3_600)
        XCTAssertEqual(r.alerted.count, 1)
        XCTAssertEqual(r.nudged, [])
        XCTAssertEqual(r.reclaimed, [])
    }

    // MARK: A clock set back (M1), and a br that hangs (M3)

    func testAClockSetBackAlertsNobodyAndDoesNotRestartTheWarmUp() async {
        let r = Rig()
        let lease = r.lease()
        let k = await r.warm()
        r.now -= 3_600
        r.readings[lease.session] = Rig.dead
        k.tick()
        XCTAssertTrue(r.quiet)
        XCTAssertEqual(k.health(lease.session), .live)
        r.readings[lease.session] = Rig.silent
        await r.run(k, 1_800)
        XCTAssertEqual(r.alerted.count, 1, "it went on counting at once")
    }

    func testAReclaimThatHangsHoldsUpNobodyElse() async {
        let r = Rig()
        let stuck = r.lease("t1")
        let other = r.lease("t2", agent: "RedFox")
        var release: CheckedContinuation<Void, Never>?
        var asked: [String] = []
        let k = LeaseKeeper(
            inputs: .init(leased: { r.leases }, reading: { r.readings[$0.session] ?? Rig.silent }, nudge: { _ in UUID() },
                          alert: { _, _ in },
                          reclaim: { lease, _ in
                              asked.append(lease.task)
                              if lease == stuck { await withCheckedContinuation { release = $0 } }
                              r.leases.removeAll { $0 == lease }
                          }),
            store: r.store, clock: nil, now: { r.now })
        func run(_ seconds: TimeInterval) async {
            for _ in 0..<Int(seconds / LeaseKeeper.period) {
                r.now += LeaseKeeper.period
                k.tick()
                for _ in 0..<5 { await Task.yield() }
            }
        }
        k.tick()
        r.readings[other.session] = Rig.working
        await run(LeaseKeeper.warmUp + 3_600)
        XCTAssertEqual(asked, ["t1"])
        r.readings[other.session] = Rig.silent
        await run(3_600)
        XCTAssertEqual(asked, ["t1", "t2"], "t2 went back, and t1 was not asked for twice")
        release?.resume()
        await k.settle()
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

    private func makeReader(_ rig: L3IntegrationRig, host: SwarmHost? = nil) -> LeaseReader {
        LeaseReader(swarm: rig.swarm, store: rig.store, host: host, usage: rig.usage, now: { [clock = rig.clock] in clock.now })
    }

    /// A missing status alone may be a lost reading of a live agent.
    func testOnlyAnEndedProcessIsDead() async throws {
        let (rig, lease) = try await launched()
        let host = FakeSwarmHost(log: SwarmCallLog())
        let ref = SessionRef(id: lease.session, agentName: lease.agentName)
        rig.markIdle(ref)
        let reader = makeReader(rig, host: host)
        XCTAssertFalse(reader.reading(lease).processDead)
        XCTAssertEqual(host.askedEnded, [lease.session], "asked while it lives too: only a process that was seen can be missed")
        rig.clearStatus(ref)
        XCTAssertFalse(reader.reading(lease).processDead, "seen alive, and its status is gone, but nothing says it ended")
        host.ended = [lease.session]
        XCTAssertTrue(reader.reading(lease).processDead)
        rig.markIdle(ref)
        XCTAssertFalse(reader.reading(lease).processDead, "it has a status")
        XCTAssertFalse(rig.store.agentProcessEnded(lease.session), "the store itself knows nothing of this tab's process")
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

    /// No status is not idle: it is unknown, transcript or none.
    func testATabWithNoStatusIsNotKnownToBeIdle() async throws {
        let (rig, lease) = try await launched()
        let ref = SessionRef(id: lease.session, agentName: lease.agentName)
        let reader = makeReader(rig)
        rig.markIdle(ref)
        XCTAssertTrue(reader.reading(lease).reachable)
        rig.clearStatus(ref)
        XCTAssertFalse(reader.reading(lease).reachable)
        XCTAssertFalse(reader.reading(lease).exempt, "it can still show Stalled")
        rig.swarm.transcriptURL = { _ in nil }
        XCTAssertFalse(reader.reading(lease).reachable)
    }

    /// An agent that reports only its turns is taken for idle when the app starts, whatever it is doing.
    func testAnAgentThatReportsOnlyItsTurnsIsNotIdleUntilItIsSeenToDoSomething() async throws {
        let (rig, held) = try await launched()
        let tab = rig.store.newSession(in: rig.projectURL, agent: .grok)
        var lease = held
        lease.session = tab.id
        rig.store.apply(.activity(.idle), to: tab.id)
        let reader = makeReader(rig)
        XCTAssertFalse(reader.reading(lease).reachable, "seeded, not seen")
        rig.store.apply(.activity(.busy), to: tab.id)
        _ = reader.reading(lease)
        rig.store.apply(.activity(.idle), to: tab.id)
        XCTAssertTrue(reader.reading(lease).reachable)

        // A turn too short for a tick to see is noted as it starts.
        let other = makeReader(rig)
        XCTAssertFalse(other.reading(lease).reachable, "the next run of the app has seen nothing")
        other.sawActivity(tab.id)
        XCTAssertTrue(other.reading(lease).reachable)
        // Its process ended, and its next status is another guess.
        rig.store.apply(.lifecycle(.absent), to: tab.id)
        XCTAssertFalse(other.reading(lease).reachable)
        rig.store.apply(.activity(.idle), to: tab.id)
        XCTAssertFalse(other.reading(lease).reachable)
    }

    func testAFrozenTabThatCannotBeWokenIsNotReachable() async throws {
        let (rig, lease) = try await launched()
        let host = FakeSwarmHost(log: SwarmCallLog())
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig, host: host)
        XCTAssertTrue(reader.reading(lease).reachable)
        host.unreachable = [lease.session]
        XCTAssertFalse(reader.reading(lease).reachable)
    }

    func testABlockedOrHandedOffAgentIsExemptAndOneOverItsLimitIsLimited() async throws {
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
        XCTAssertEqual(reader.reading(lease).limited, "out of usage", "its account is over hard, and nobody said until when")
        XCTAssertFalse(reader.reading(lease).exempt)
    }

    /// The agent said BLOCKED:, and its process then ended. Nobody can answer it.
    func testABlockDoesNotExemptAnAgentWhoseProcessEnded() async throws {
        let (rig, lease) = try await launched()
        let ref = SessionRef(id: lease.session, agentName: lease.agentName)
        let host = FakeSwarmHost(log: SwarmCallLog())
        let reader = makeReader(rig, host: host)
        rig.markIdle(ref)
        rig.swarm.recordSignals([.blocked("which key?")], session: lease.session)
        func verdicts(_ seconds: Int) -> [LeaseVerdict] {
            var state = LeaseState(task: lease.task)
            return (0..<(seconds / 20)).map { _ in AgentLeasePolicy.step(&state, reader.reading(lease), elapsed: 20) }
        }
        XCTAssertEqual(Set(verdicts(7_200).map { "\($0)" }), ["live"], "blocked and idle")
        rig.clearStatus(ref)
        XCTAssertEqual(Set(verdicts(7_200).map { "\($0)" }), ["live"], "its status is lost, but nothing says it ended")
        host.ended = [lease.session]
        XCTAssertEqual(verdicts(140), [.live] + Array(repeating: .grace, count: 5) + [.reclaim("its process ended")],
                       "the two minutes start after its last output")

        rig.swarm.beginHandoff(project: lease.project, task: lease.task)
        XCTAssertEqual(Set(verdicts(7_200).map { "\($0)" }), ["live"], "handing off")
        rig.swarm.endAllHandoffs()
        rig.markIdle(ref)
        XCTAssertEqual(Set(verdicts(7_200).map { "\($0)" }), ["live"], "it has a status, so it is there")
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertEqual(Set(verdicts(7_200).map { "\($0)" }), ["live"], "blocked and out of usage")
    }

    /// What it wrote may say that it is blocked.
    func testOnlyAnAgentWhoseTranscriptIsReadIsReadable() async throws {
        let (rig, held) = try await launched()
        let reader = makeReader(rig)
        XCTAssertTrue(reader.reading(held).readable)
        for (agent, readable) in [(AgentID.claude, true), (.codex, true), (.grok, true), (.opencode, true), (.gemini, false)] {
            var lease = held
            lease.session = rig.store.newSession(in: rig.projectURL, agent: agent).id
            XCTAssertEqual(reader.reading(lease).readable, readable, "\(agent)")
        }
        rig.swarm.transcriptURL = { _ in nil }
        XCTAssertFalse(reader.reading(held).readable, "no transcript")
    }

    /// With no reset time, a limit exempts for five hours from when it was first seen.
    func testARateLimitWithNoResetTimeExemptsForFiveHours() async throws {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertNotNil(reader.reading(lease).limited)
        rig.clock.advance(5 * 3_600 - 1)
        XCTAssertNotNil(reader.reading(lease).limited)
        rig.clock.advance(1)
        XCTAssertNil(reader.reading(lease).limited)
        rig.store.apply(.apiError(nil), to: lease.session)
        XCTAssertNil(reader.reading(lease).limited)
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertNotNil(reader.reading(lease).limited, "a new limit")
        rig.store.apply(.apiError(SessionAPIError(status: 529, kind: "overloaded")), to: lease.session)
        XCTAssertNil(reader.reading(lease).limited, "not a rate limit")
        XCTAssertTrue(reader.reading(lease).failing)
        rig.store.apply(.apiError(nil), to: lease.session)
        XCTAssertFalse(reader.reading(lease).failing)
    }

    func testARateLimitExemptsUntilItsAccountResets() async throws {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        let account = try XCTUnwrap(rig.swarm.record(id: lease.swarm)?.agent(lease.session)?.lease?.account)
        rig.usage.ledger.ingest(UsageReading(account: account, windows: [UsageWindow(name: "five_hour", utilization: 1, resetsAt: rig.now + 1_800)],
                                             readAt: rig.now, source: "test", hardRejection: true))
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertEqual(reader.reading(lease).limited, "out of usage until \(LeaseReader.clock(rig.now + 1_800, now: rig.now))")
        XCTAssertFalse(reader.reading(lease).failing, "out of usage, not failing")
        rig.clock.advance(1_799)
        XCTAssertNotNil(reader.reading(lease).limited)
        rig.clock.advance(1)
        XCTAssertNil(reader.reading(lease).limited, "the error still shows, but the limit has reset")
        XCTAssertFalse(reader.reading(lease).failing, "so a nudge can start it again")
    }

    /// The ledger's 15-minute guess for a refusal that named no time is not a reset time.
    func testARefusalsGuessedBackoffIsNotAResetTime() async throws {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        let reader = makeReader(rig)
        let account = try XCTUnwrap(rig.swarm.record(id: lease.swarm)?.agent(lease.session)?.lease?.account)
        rig.usage.ledger.ingest(UsageReading(account: account, windows: [], readAt: rig.now, source: "test", hardRejection: true))
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: lease.session)
        XCTAssertNotNil(reader.reading(lease).limited)
        rig.clock.advance(3_600)
        XCTAssertNotNil(reader.reading(lease).limited)
    }

    // MARK: The whole app

    /// The real readings, notifier and controller: the agent is told, the person is told, and the
    /// task goes back with the tab left open.
    func testASilentAgentsTaskGoesBackThroughTheSwarm() async throws {
        let (rig, lease) = try await launched()
        XCTAssertNotNil(rig.swarm.leaseHealth, "the composition builds the keeper")
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        rig.brShows("fx-valid", status: "in_progress", assignee: lease.agentName)
        let keeper = LeaseKeeper.live(swarm: rig.swarm, store: rig.store, usage: rig.usage, clock: nil, now: { [clock = rig.clock] in clock.now })
        for _ in 0..<(6 + 179) { rig.clock.advance(20); keeper.tick(); await keeper.settle() }
        XCTAssertEqual(nudges(rig), [LeaseKeeper.nudgeText(task: "fx-valid")])
        XCTAssertEqual(nudges(rig).first, "Flight Deck: you hold task fx-valid and have been quiet for 15 minutes. Carry on. If you are done, commit and run `br close fx-valid`. If you wait for other work, write one line that starts with WAITING: and names its task. If you need a person, write one that starts with BLOCKED:.")
        XCTAssertEqual(rig.notifier.notes.filter { $0.session == lease.session }.map(\.title), ["\(lease.agentName) stopped making progress"])
        func returned() -> Bool { rig.runner.argv.contains { $0.starts(with: ["br", "update", "fx-valid", "--status", "open"]) } }
        XCTAssertFalse(returned())
        rig.clock.advance(20); keeper.tick(); await keeper.settle()
        rig.clock.advance(20); keeper.tick(); await keeper.settle()
        XCTAssertTrue(returned())
        XCTAssertEqual(rig.swarm.record(id: lease.swarm)?.agent(lease.session)?.state, .done)
        XCTAssertTrue(rig.store.sessionExists(lease.session))
    }

    private func nudges(_ rig: L3IntegrationRig) -> [String] { rig.spy.sent.filter { $0.hasPrefix("Flight Deck: you hold") } }

    /// An idle agent whose screen cannot be read yet, so its nudge waits in the tab's queue.
    private func waitingNudge() async throws -> (L3IntegrationRig, LeaseKeeper.Leased, LeaseKeeper) {
        let (rig, lease) = try await launched()
        rig.markIdle(SessionRef(id: lease.session, agentName: lease.agentName))
        rig.spy.viewportIsReadable = false
        let keeper = LeaseKeeper.live(swarm: rig.swarm, store: rig.store, usage: rig.usage, clock: nil, now: { [clock = rig.clock] in clock.now })
        for _ in 0..<(7 + 45) { rig.clock.advance(20); keeper.tick() } // the first tick counts nothing
        XCTAssertEqual(nudges(rig), [])
        return (rig, lease, keeper)
    }

    private func readScreenAndFlush(_ rig: L3IntegrationRig) {
        rig.spy.viewportIsReadable = true
        rig.store.flushPromptQueueForTesting()
    }

    func testAWaitingNudgeIsTypedOnceItsTabTakesIt() async throws {
        let (rig, lease, keeper) = try await waitingNudge()
        let saved = { LeaseStore(root: rig.swarm.store.root).load()[lease.session]?.state.nudges }
        XCTAssertEqual(saved(), 0)
        readScreenAndFlush(rig)
        XCTAssertEqual(nudges(rig).count, 1)
        keeper.clockTick()
        XCTAssertEqual(saved(), 1)
    }

    /// The turn starts and the queue flushes with no tick of the keeper's in between.
    func testAWaitingNudgeNeverLandsInTheTurnThatJustStarted() async throws {
        let (rig, lease, keeper) = try await waitingNudge()
        rig.store.applyRegistryForTesting([lease.session: SessionStatus(activity: .busy)])
        readScreenAndFlush(rig)
        XCTAssertEqual(nudges(rig), [])
        withExtendedLifetime(keeper) {}
    }

    func testAWaitingNudgeNeverNamesATaskTheAgentNoLongerHolds() async throws {
        let (rig, lease, keeper) = try await waitingNudge()
        XCTAssertTrue(rig.swarm.stop(swarm: lease.swarm))
        readScreenAndFlush(rig)
        XCTAssertEqual(nudges(rig), [])
        withExtendedLifetime(keeper) {}
    }

    // MARK: A frozen tab (I1)

    private final class Daemons: DaemonControlling {
        var conted: [UUID] = []
        func isLive(_ id: UUID) -> Bool { false }
        func isLive(socketPath: String) -> Bool { false }
        func daemonPID(_ id: UUID) -> pid_t? { 99_999_999 }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) {}
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) { conted.append(id) }
    }
    private final class Provider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }
    private struct Reporter: AgentLaunchFailureReporting { func report(_ error: AgentLaunchError) {} }
    /// A display that is asleep until the test lights it, and would light if anyone asked.
    private final class Display: DisplayInspecting, DisplayWaking, @unchecked Sendable {
        var isDrawable = true
        var lit = 0
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool { light() }
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool { light() }
        private func light() -> Bool { lit += 1; isDrawable = true; return true }
    }

    /// An idle claude tab that freezes at the next `sleepController.tick()`.
    private func sleepyTab(in project: URL, _ root: URL, _ daemons: Daemons, _ provider: Provider, _ display: Display,
                           _ spy: SpyInjector, agent: AgentID = .claude) -> (SessionStore, Session) {
        let preferences = PreferencesStore(persistence: nil)
        preferences.sleepIdleThresholdSeconds = 0
        let store = SessionStore(provider: provider, persistence: nil, preferences: preferences, daemonControl: daemons)
        store.sleepProbeQueue = nil
        store.launchFailureReporter = Reporter()
        store.statusRootOverride = root.appendingPathComponent("status")
        store.hookEventDirectoryOverride = root.appendingPathComponent("hooks")
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        store.display = display
        store.displayWaker = display
        let tab = store.newSession(in: project, agent: agent)
        store.selectedSessionID = store.newSession(in: project, agent: .claude).id
        store.apply(.activity(.idle), to: tab.id)
        return (store, tab)
    }

    /// A returned task's agent is told only where that wakes nothing: a frozen tab stays frozen.
    func testAFrozenTabIsNotToldAndNotWoken() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("frozen-\(UUID().uuidString)", isDirectory: true)
        let daemons = Daemons(), provider = Provider(), display = Display(), spy = SpyInjector()
        let (store, tab) = sleepyTab(in: root.appendingPathComponent("project"), root, daemons, provider, display, spy)
        var told: [String] = [], arrives = true
        let unwired = await store.tellAgent(tab.id, "zero")
        XCTAssertFalse(unwired)
        var may = await store.canTell(tab.id)
        XCTAssertFalse(may)
        store.appNotice = { id, text in XCTAssertEqual(id, tab.id); told.append(text); return arrives }
        may = await store.canTell(tab.id)
        XCTAssertTrue(may)
        let awake = await store.tellAgent(tab.id, "one")
        XCTAssertTrue(awake)
        store.apply(.activity(.busy), to: tab.id)
        may = await store.canTell(tab.id)
        XCTAssertFalse(may, "only once it is idle")
        store.apply(.activity(.idle), to: tab.id)
        arrives = false
        let refused = await store.tellAgent(tab.id, "two")
        XCTAssertFalse(refused)

        store.sleepController.tick()
        XCTAssertTrue(store.sleepController.asleep.contains(tab.id), "precondition: the tab froze")
        for lit in [true, false] {
            display.isDrawable = lit
            may = await store.canTell(tab.id)
            XCTAssertFalse(may)
            let frozen = await store.tellAgent(tab.id, "three")
            XCTAssertFalse(frozen)
        }
        XCTAssertEqual(told, ["one", "two"])
        XCTAssertTrue(store.sleepController.asleep.contains(tab.id))
        XCTAssertEqual(daemons.conted, [])
        XCTAssertEqual(display.lit, 0)
    }

    /// A Grok tab is typed at, so what a person has half written there must be out of the way. Claude
    /// has an inbox, and what its person is typing is left alone.
    func testATabIsNotToldOverAHalfWrittenPrompt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("draft-\(UUID().uuidString)", isDirectory: true)
        for agent in [AgentID.grok, .claude] {
            let spy = SpyInjector()
            let (store, tab) = sleepyTab(in: root.appendingPathComponent("project"), root, Daemons(), Provider(), Display(), spy, agent: agent)
            store.appNotice = { _, _ in true }
            for (screen, expected) in [("tui-idle.synthetic", true), ("tui-draft.synthetic", false), ("tui-draft-multiline.synthetic", false)] {
                spy.viewportOverride = try GrokScreenTests.screen(screen)
                let may = await store.canTell(tab.id)
                XCTAssertEqual(may, expected || agent == .claude, "\(agent) \(screen)")
            }
            spy.viewportIsReadable = false
            spy.viewportOverride = nil
            let may = await store.canTell(tab.id)
            XCTAssertEqual(may, agent == .claude, "\(agent): a screen that cannot be read")
        }
    }

    /// codex's shared daemon: says whether it holds the thread.
    private final class CodexDaemon: CodexTransport {
        var onLine: ((String) -> Void)?
        /// Nil: it refuses to say.
        var status: String? = "idle"
        func send(_ line: String) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let id = object["id"] as? Int else { return }
            switch (object["method"] as? String, status) {
            case ("thread/start"?, _):
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"01a01269-baa6-7493-8d15-8fa21bcb602b","cwd":"/tmp","path":"/r/x.jsonl"}}}"#)
            case ("thread/read"?, let status?): onLine?(#"{"id":\#(id),"result":{"thread":{"status":{"type":"\#(status)"}}}}"#)
            case ("thread/read"?, nil): onLine?(#"{"id":\#(id),"error":{"code":-32600,"message":"no"}}"#)
            default: onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }

    /// A codex thread has an inbox only while its daemon holds it. Otherwise the notice is typed.
    func testACodexTabIsNotToldOverAHalfWrittenPrompt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("project"), spy = SpyInjector(), codex = CodexDaemon()
        let (store, _) = sleepyTab(in: project, root, Daemons(), Provider(), Display(), spy)
        store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")
        var adapter = CodexAdapter(rpc: CodexRPC(transport: codex), rolloutExists: { _ in true })
        adapter.sharedSocketPath = "/tmp/codex.sock"
        // Preferences' own account as well as none: an override nothing finds would look for the real codex.
        for account in [store.preferences?.account(for: .codex, project: project.path)?.id, nil] {
            store.overrideAdapter(adapter, for: .codex, account: account)
        }
        let id = try await store.createSession(agent: .codex, in: project.path, selecting: false).get()
        store.apply(.activity(.idle), to: id)
        store.appNotice = { _, _ in true }
        let footer = "\n\n  gpt-5.6-sol default · /tmp/work"
        let empty = "› \(CodexTextChannel.placeholder)" + footer, draft = "› write the migration notes" + footer
        for (status, screen, expected) in [("idle", draft, true), ("idle", empty, true), ("notLoaded", draft, false), ("notLoaded", empty, true),
                                           (nil, draft, false), (nil, empty, true)] as [(String?, String, Bool)] {
            codex.status = status
            spy.viewportOverride = screen
            let may = await store.canTell(id)
            XCTAssertEqual(may, expected, "\(status ?? "no answer"): \(screen)")
        }
    }

    func testAFrozenTabIsWokenForItsNudgeButTheDisplayIsNeverLit() async throws {
        let rig = try L3IntegrationRig.standard() // for its clock and usage
        let daemons = Daemons(), provider = Provider(), display = Display(), spy = SpyInjector()
        let (store, tab) = sleepyTab(in: rig.projectURL, rig.root.appendingPathComponent("frozen"), daemons, provider, display, spy)
        let fakes = SwarmRig()
        fakes.store.save([fakes.record(agents: [SwarmAgentRecord(session: tab.id, agentName: "BlueLake", block: SwarmFixtures.block(),
                                                                lease: nil, task: "t1", state: .working, stateSince: SwarmFixtures.at)])])
        let swarm = SwarmService(store: fakes.store, backend: fakes.backend, launcher: fakes.launcher, spawner: nil, host: store,
                                 registry: RoutingCapabilityRegistry([]), clock: nil, now: { [clock = rig.clock] in clock.now })
        let keeper = LeaseKeeper.live(swarm: swarm, store: store, usage: rig.usage, clock: nil, now: { [clock = rig.clock] in clock.now })
        func run(_ seconds: TimeInterval) {
            for _ in 0..<Int(seconds / 20) { rig.clock.advance(20); keeper.tick(); store.flushPromptQueueForTesting() }
        }

        store.sleepController.tick()
        XCTAssertTrue(store.sleepController.asleep.contains(tab.id), "precondition: the tab froze")
        display.isDrawable = false
        run(120 + 3 * 3_600)
        XCTAssertEqual(display.lit, 0)
        XCTAssertEqual(daemons.conted, [])
        XCTAssertEqual(spy.sent, [])
        XCTAssertFalse(keeper.isDue(try XCTUnwrap(LeaseKeeper.leased(in: swarm.allRecords).first)), "and it keeps its task")
        XCTAssertEqual(keeper.health(tab.id), .stalled("silent for 30 minutes", alerts: true))

        display.isDrawable = true // someone came back to the Mac
        run(20)
        XCTAssertEqual(daemons.conted, [tab.id], "woken")
        XCTAssertEqual(spy.sent.filter { $0 == LeaseKeeper.nudgeText(task: "t1") }.count, 1, "and nudged")
        XCTAssertEqual(display.lit, 0)
    }

    // MARK: A channel that reports the turn before it answers the send (N1)

    /// OpenCode's server, holding every prompt's answer until the test lets it go.
    private final class HeldHTTP: OpenCodeHTTP, @unchecked Sendable {
        let scripted = ScriptedOpenCodeHTTP()
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var sentCount = 0
        var sent: Int { lock.withLock { sentCount } }
        func send(_ request: OpenCodeRequest) async throws -> (status: Int, body: Data) {
            if request.path.hasSuffix("/prompt_async") {
                await withCheckedContinuation { held in lock.withLock { sentCount += 1; waiting.append(held) } }
            }
            return try await scripted.send(request)
        }
        func answer() {
            let held = lock.withLock { defer { waiting = [] }; return waiting }
            held.forEach { $0.resume() }
        }
    }

    func testANudgeThatStartsItsTurnBeforeItsSendFinishesCountsAndThreeIsTheMost() async throws {
        let rig = try L3IntegrationRig.standard() // for its clock and usage
        let workspace = rig.root.appendingPathComponent("opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let database = try SyntheticOpenCodeDatabase()
        try database.session("ses_new", directory: workspace.path, title: "session 1")
        let server = FakeOpenCodeServer(databaseURL: database.url), runtime = FakeAgentRuntime(), spy = SpyInjector(), provider = Provider()
        let http = HeldHTTP()
        spy.viewportOverride = try OpenCodeFixtures.screen("idle-composer")
        let store = SessionStore(provider: provider, persistence: nil)
        store.transcriptsRootOverride = workspace
        store.launchFailureReporter = Reporter()
        store.appIsActive = { false }
        store.titleResolver = { _, _, done in done(nil) }
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        var adapter = OpenCodeAdapter(server: server)
        adapter.mirrorRoot = workspace.appendingPathComponent("mirror")
        adapter.transport = { _ in http }
        store.overrideAdapter(adapter, for: .opencode, account: nil)
        store.overrideRuntime(runtime, for: .opencode, account: nil)
        http.scripted.on("POST", "/session", json: ["id": "ses_new", "title": "session 1", "directory": workspace.path])
        http.scripted.on("POST", "/session/ses_new/prompt_async", status: 204)
        guard case .success(let tab) = await store.createSession(agent: .opencode, in: workspace.path) else { return XCTFail("no tab") }

        let fakes = SwarmRig()
        fakes.store.save([fakes.record(agents: [SwarmAgentRecord(session: tab, agentName: "BlueLake", block: SwarmFixtures.block(),
                                                                lease: nil, task: "t1", state: .working, stateSince: SwarmFixtures.at)])])
        let swarm = SwarmService(store: fakes.store, backend: fakes.backend, launcher: fakes.launcher, spawner: nil, host: store,
                                 registry: RoutingCapabilityRegistry([]), clock: nil, now: { [clock = rig.clock] in clock.now })
        store.useSwarmService(swarm)
        // It can be read, and never grows.
        let transcript = workspace.appendingPathComponent("transcript.jsonl")
        try Data("{}\n".utf8).write(to: transcript)
        swarm.transcriptURL = { _ in transcript }
        let keeper = LeaseKeeper.live(swarm: swarm, store: store, usage: rig.usage, clock: nil, now: { [clock = rig.clock] in clock.now })
        func run(_ seconds: TimeInterval) { for _ in 0..<Int(seconds / 20) { rig.clock.advance(20); keeper.tick() } }
        func until(_ met: () -> Bool) async { for _ in 0..<500 where !met() { try? await Task.sleep(nanoseconds: 2_000_000) } }
        let nudges = { LeaseStore(root: fakes.store.root).load()[tab]?.state.nudges }

        store.apply(.activity(.busy), to: tab) // the run has seen it do something
        keeper.tick()
        run(LeaseKeeper.warmUp)
        for spell in 1...4 {
            store.apply(.activity(.idle), to: tab)
            run(1_000)
            let expected = min(spell, 3)
            await until { http.sent == expected }
            XCTAssertEqual(http.sent, expected, "spell \(spell): one nudge, and no more than three for the claim")
            store.apply(.activity(.busy), to: tab) // the turn it started, before the send is answered
            run(40)
            http.answer()
            await until { keeper.clockTick(); return nudges() == expected }
            XCTAssertEqual(nudges(), expected, "spell \(spell)")
        }
        // Its three nudges are spent, so an hour's silence now takes the task.
        store.apply(.activity(.idle), to: tab)
        run(3_580)
        let lease = try XCTUnwrap(LeaseKeeper.leased(in: swarm.allRecords).first)
        XCTAssertFalse(keeper.isDue(lease))
        run(20)
        XCTAssertTrue(keeper.isDue(lease))
        XCTAssertEqual(http.sent, 3)
        withExtendedLifetime((runtime, server, database, provider)) {}
    }
}
