import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// A landing service that says what a test tells it to.
@MainActor
final class FakeLandings: LandingSurface {
    var views: [UUID: WireLanding] = [:]
    var logs: [UUID: URL] = [:]
    var refusal: String?
    var integrator: UUID?
    private(set) var retried: [UUID] = []
    func view(_ swarm: UUID) -> WireLanding? { views[swarm] }
    func log(_ swarm: UUID) -> URL? { logs[swarm] }
    func retry(_ swarm: UUID) async -> String? { retried.append(swarm); return refusal }
    func isIntegrator(_ session: UUID) -> Bool { session == integrator }
}

/// Every line that an intake's card has about its branch and its landing.
@MainActor
final class LaneCardTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let branch = "fc/history-1a2b3c4d"

    private func record(_ state: SwarmState = .running, onBranch: Bool = true) -> SwarmRecord {
        var record = SwarmRecord(id: UUID(), project: "/p", cap: 3, poolCaps: [:], filter: .intake(id: UUID(), tasks: ["t"]), state: state,
                                 agents: [], createdAt: now)
        if onBranch {
            record.lane = .branch(name: branch, worktree: "/p.fc/history-1a2b3c4d")
            record.laneIndex = 1
            record.laneMade = true
        }
        return record
    }

    private func landing(_ stage: LandingStage, _ line: String, minutes: Double = 12, needsYou: Bool = false) -> WireLanding {
        WireLanding(stage: stage.rawValue, line: line, wave: 2, since: now - minutes * 60, needsYou: needsYou)
    }

    private func lines(_ record: SwarmRecord, _ change: (inout LaneCard.Facts) -> Void = { _ in }) -> [LaneCard.Line] {
        var facts = LaneCard.Facts(record: record)
        change(&facts)
        return LaneCard(facts, now: now).lines
    }

    // MARK: The branch

    func testAnIntakeWithMainToItselfHasNoLines() {
        for state in [SwarmState.running, .paused, .idle, .draining, .stopped] {
            XCTAssertEqual(lines(record(state, onBranch: false)), [])
            XCTAssertFalse(LaneCard.isNeeded(record(state, onBranch: false), landing: nil, status: nil))
        }
    }

    func testAnIntakeOnItsBranchNamesIt() {
        for state in [SwarmState.running, .paused, .idle, .draining] {
            XCTAssertEqual(lines(record(state)), [.init(subject: .branch, text: "On branch \(branch)")])
        }
    }

    func testABranchThatIsBeingMade() {
        var making = record()
        making.hold = .preparing
        making.laneMade = false
        XCTAssertEqual(lines(making).map(\.text), ["Making its branch \(branch)"])
        making.state = .paused
        making.banner = "Its worktree could not be made: git was not done after 10 minutes"
        XCTAssertEqual(lines(making), [], "the banner says it, and there is no branch to be on")
        making.banner = SwarmStore.restartBanner
        XCTAssertEqual(lines(making).map(\.text), ["Making its branch \(branch)"], "that banner is about something else")
    }

    func testAnIntakeThatSharesMainSaysWhyAndHowToChangeIt() {
        var shared = record(onBranch: false)
        shared.laneNote = "separate branches are not set up"
        XCTAssertEqual(lines(shared), [.init(subject: .branch, text: "Shares main: separate branches are not set up", actions: [.setUp])])
        shared.laneNote = "the commands for separate branches wait for your approval"
        XCTAssertEqual(lines(shared).first?.text, "Shares main: the commands for separate branches wait for your approval")
        XCTAssertEqual(lines(shared).first?.actions, [.setUp])
        XCTAssertEqual(lines(shared) { $0.isSetUp = true },
                       [.init(subject: .branch, text: "Shares main: it started before separate branches were set up")])
        shared.laneNote = LaneKeeper.tasksInMain
        XCTAssertEqual(lines(shared), [.init(subject: .branch, text: "Shares main: its agents still have tasks in the main checkout")],
                       "no setting changes that")
        shared.state = .stopped
        XCTAssertEqual(lines(shared), [])
    }

    // MARK: The landing

    func testTheLandingComesFirstAndTellsItsMinutes() {
        let testing = landing(.testing, "Landing wave 2 · running tests")
        XCTAssertEqual(lines(record()) { $0.landing = testing }.map(\.text),
                       ["Landing wave 2 · running tests\u{A0}·\u{A0}12\u{A0}min", "On branch \(branch)"])
        XCTAssertEqual(lines(record()) { $0.landing = testing; $0.hasLog = true }.first?.actions, [.showLog])
        XCTAssertEqual(lines(record()) { $0.landing = testing }.first?.actions, [])
        XCTAssertEqual(lines(record()) { $0.landing = testing }.first?.needsYou, false)
    }

    func testOnlyWhatEndsByItselfCountsTheMinutes() {
        for stage in LandingStage.allCases {
            let timed = ![.waitingForMain, .landed, .halted].contains(stage)
            XCTAssertEqual(LaneCard.text(landing(stage, "Landing"), now: now), timed ? "Landing\u{A0}·\u{A0}12\u{A0}min" : "Landing", "\(stage)")
        }
        XCTAssertEqual(LaneCard.text(landing(.waitingForMain, "Landing waits for CopperDuck to commit Router.swift"), now: now),
                       "Landing waits for CopperDuck to commit Router.swift")
        var newer = landing(.testing, "Landing in some new way"); newer.stage = "somethingNewer"
        XCTAssertEqual(LaneCard.text(newer, now: now), "Landing in some new way")
    }

    func testTheMinutesAreWordedForAPerson() {
        func time(_ minutes: Double) -> String? { LaneCard.elapsed(since: now - minutes * 60, now: now) }
        XCTAssertNil(time(0.9))
        XCTAssertNil(time(-3), "a clock that was set back")
        XCTAssertEqual(time(1), "1 min")
        XCTAssertEqual(time(59.9), "59 min")
        XCTAssertEqual(time(60), "1 h")
        XCTAssertEqual(time(125), "2 h 5 min")
    }

    func testAStoppedLandingCanBeActedOn() {
        let stopped = landing(.halted, "Landing stopped: main changed the same files 3 times", needsYou: true)
        let line = lines(record()) { $0.landing = stopped; $0.hasLog = true }.first
        XCTAssertEqual(line, .init(subject: .landing, text: "Landing stopped: main changed the same files 3 times", needsYou: true,
                                   actions: [.showLog, .retry]))
        XCTAssertEqual(lines(record()) { $0.landing = stopped }.first?.actions, [.retry])
    }

    /// Retry would only say again what it waits for.
    func testALandingThatWaitsForYourFileHasNoRetry() {
        let waits = landing(.waitingForMain, "Landing waits for you to commit Package.swift", needsYou: true)
        XCTAssertEqual(lines(record()) { $0.landing = waits }.first, .init(subject: .landing, text: waits.line, needsYou: true))
    }

    func testCodeThatIsMissingHasItsLine() {
        XCTAssertEqual(lines(record()) { $0.waiting = "Waiting for Router to reach this branch" }.map(\.text),
                       ["Waiting for Router to reach this branch", "On branch \(branch)"])
        let waiting = IntakeDisplayStatus(state: .released, execution: .waiting, waitingOn: ["Router"], waitingForCode: ["Router"])
        XCTAssertTrue(LaneCard.isNeeded(record(onBranch: false), landing: nil, status: waiting), "main can wait for a branch too")
    }

    // MARK: After the swarm

    func testAStoppedSwarmWithABranchSaysThatItIsKept() {
        var stopped = record(.stopped)
        stopped.stopCause = .byHand
        let text = "Stopped. Branch \(branch) is kept until its work lands"
        XCTAssertEqual(lines(stopped), [.init(subject: .branch, text: text)], "Run Tasks… goes on in it")
        XCTAssertEqual(lines(stopped) { $0.allTasksClosed = true }, [.init(subject: .branch, text: text, actions: [.retry])],
                       "nothing is left to run, only to land")
        let halted = landing(.halted, "Landing stopped: its tests fail", needsYou: true)
        XCTAssertEqual(lines(stopped) { $0.landing = halted; $0.allTasksClosed = true },
                       [.init(subject: .landing, text: halted.line, needsYou: true, actions: [.retry]),
                        .init(subject: .branch, text: "Branch \(branch) is kept until its work lands")], "one Retry, and Stopped once")
    }

    func testABranchThatLandedIsShownOnlyWhenItWasKept() {
        var landed = record(.stopped)
        landed.stopCause = .finished
        XCTAssertEqual(lines(landed), [])
        XCTAssertEqual(lines(landed) { $0.keptBecause = "it has uncommitted changes" }.map(\.text),
                       ["Branch \(branch) has landed and is kept: it has uncommitted changes"])
        landed.laneMade = false
        XCTAssertEqual(lines(landed) { $0.keptBecause = "x" }, [], "it is gone")
    }

    // MARK: The release

    func testTheReleaseBarSaysWhereTheTasksWillRun() {
        XCTAssertNil(LaneCard.start(nil))
        XCTAssertNil(LaneCard.start(.main(note: nil)), "it gets main to itself")
        XCTAssertEqual(LaneCard.start(.branch(name: branch, worktree: "/w", index: 1)),
                       .init(subject: .branch, text: "Will start on its own branch: another intake is running"))
        XCTAssertEqual(LaneCard.start(.main(note: "separate branches are not set up")),
                       .init(subject: .branch, text: "Will share main: separate branches are not set up", actions: [.setUp]))
    }

    // MARK: From the service

    private func service(_ records: [SwarmRecord]) -> (SwarmService, FakeLandings, SwarmRig) {
        let rig = SwarmRig()
        rig.store.save(records)
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: rig.host,
                                   registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        let landings = FakeLandings()
        service.landings = landings
        return (service, landings, rig)
    }

    func testWhatMainLacksOfAnIntakesWork() throws {
        func ask(_ record: SwarmRecord, _ landing: WireLanding? = nil) throws -> IntakeLanding? {
            let (service, landings, _) = service([record])
            landings.views[record.id] = landing
            return service.landing(project: record.project, intake: try XCTUnwrap(record.intake))
        }
        XCTAssertNil(try ask(record(onBranch: false)))
        XCTAssertEqual(try ask(record()), .due)
        XCTAssertEqual(try ask(record(), landing(.testing, "Landing")), .open(needsYou: false))
        XCTAssertEqual(try ask(record(), landing(.halted, "Landing stopped", needsYou: true)), .open(needsYou: true))
        for (cause, expected) in [(SwarmStopCause.byHand, IntakeLanding.left), (.turnedOff, .left), (.finished, nil)] as [(SwarmStopCause, IntakeLanding?)] {
            var stopped = record(.stopped)
            stopped.stopCause = cause
            XCTAssertEqual(try ask(stopped), expected, "\(cause)")
            stopped.laneMade = false
            XCTAssertNil(try ask(stopped), "\(cause), and the branch is gone")
        }
    }

    func testTheReasonForAKeptBranchComesFromTheLog() throws {
        var landed = record(.stopped)
        landed.stopCause = .finished
        let (service, _, rig) = service([landed])
        XCTAssertNil(service.keptBecause(landed))
        rig.store.append(SwarmLogEntry(at: now, kind: .lane, detail: LaneKeeper.kept(try XCTUnwrap(landed.laneRef), because: "its worktree is locked")),
                         swarm: landed.id)
        XCTAssertEqual(service.keptBecause(landed), "its worktree is locked")
        rig.store.append(SwarmLogEntry(at: now, kind: .lane, detail: "works on \(branch)"), swarm: landed.id)
        XCTAssertNil(service.keptBecause(landed), "it was used again since")
    }

    func testTheCardsSummaryLeavesOutWhatHasItsOwnLine() {
        var making = record()
        making.hold = .preparing
        XCTAssertEqual(SwarmAnnotations.header(making, contested: 0).text, "swarm 0/3 · making its branch")
        XCTAssertEqual(SwarmAnnotations.header(making, contested: 0, showsHold: false).text, "swarm 0/3")
    }

    func testTheIntegratorsTabSaysWhatItIs() {
        let (service, landings, _) = service([])
        let tab = UUID()
        XCTAssertNil(service.annotation(for: tab))
        landings.integrator = tab
        XCTAssertEqual(service.annotation(for: tab)?.taskChip, "Integrator")
        XCTAssertNil(service.annotation(for: UUID()))
    }
}
