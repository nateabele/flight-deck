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
    /// Runs inside `retry`, before it answers.
    var duringRetry: (() -> Void)?
    var integrator: UUID?
    private(set) var retried: [UUID] = []
    func view(_ swarm: UUID) -> WireLanding? { views[swarm] }
    func log(_ swarm: UUID) -> URL? { logs[swarm] }
    func retry(_ swarm: UUID) async -> String? { retried.append(swarm); duringRetry?(); return refusal }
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

    /// Branches are not offered there, so there is no button.
    func testAnIntakeBesideAgentsWithTheirOwnWorktreesSaysWhy() {
        var shared = record(onBranch: false)
        shared.laneNote = LaneKeeper.ownWorktrees
        XCTAssertEqual(lines(shared), [.init(subject: .branch, text: "Shares main: this project's agents already use their own worktrees")])
        XCTAssertEqual(lines(shared) { $0.isSetUp = true },
                       [.init(subject: .branch, text: "Shares main: it started before separate branches were set up")])
        XCTAssertEqual(LaneCard.start(.main(note: LaneKeeper.ownWorktrees)),
                       .init(subject: .branch, text: "Will share main: this project's agents already use their own worktrees"))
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
        let text = "Branch \(branch) is kept until its work lands"
        XCTAssertEqual(lines(stopped), [.init(subject: .branch, text: text)], "Run Tasks… goes on in it")
        XCTAssertEqual(lines(stopped) { $0.allTasksClosed = true }, [.init(subject: .branch, text: text, actions: [.land])],
                       "nothing is left to run, only to land")
        XCTAssertEqual(LaneLine.title(.land), "Land Its Work")
        let halted = landing(.halted, "Landing stopped: its tests fail", needsYou: true)
        XCTAssertEqual(lines(stopped) { $0.landing = halted; $0.allTasksClosed = true },
                       [.init(subject: .landing, text: halted.line, needsYou: true, actions: [.retry]),
                        .init(subject: .branch, text: text)], "one button that starts it")
    }

    func testABranchThatLandedIsShownOnlyWhenItWasKept() {
        var landed = record(.stopped)
        landed.stopCause = .finished
        XCTAssertEqual(lines(landed), [])
        landed.keptBecause = "it has uncommitted changes"
        XCTAssertEqual(lines(landed) { $0.hasFolder = true },
                       [.init(subject: .branch, text: "Branch \(branch) has landed. Its folder /p.fc/history-1a2b3c4d is kept: it has uncommitted changes",
                              actions: [.showFolder])])
        landed.lane = .branch(name: branch, worktree: NSHomeDirectory() + "/p.fc/x")
        XCTAssertTrue(lines(landed) { $0.hasFolder = true }[0].text.contains(" ~/p.fc/x "), "as a person writes it")
        landed.keptBecause = "only its branch is left: git stopped with exit code 1"
        XCTAssertEqual(lines(landed), [.init(subject: .branch, text: "Branch \(branch) has landed and is kept: only its branch is left: git stopped with exit code 1")])
        landed.laneMade = false
        XCTAssertEqual(lines(landed), [], "it is gone")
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

    // MARK: The buttons

    private func desk(_ record: SwarmRecord) -> (SwarmService, FakeLandings, LaneDesk) {
        let (service, landings, rig) = service([record])
        rigs.append(rig)
        return (service, landings, service.laneDesk)
    }
    private var rigs: [SwarmRig] = []

    private func settle(_ desk: LaneDesk) async { for _ in 0..<500 where !desk.retrying.isEmpty { await Task.yield() } }

    /// The reason is gone from the screen otherwise before anybody has read it: a landing that stands still is
    /// still reported again and again.
    func testRetrysAnswerStaysWhileTheLandingNeedsYou() async {
        let record = record()
        let (service, landings, desk) = desk(record)
        landings.views[record.id] = landing(.halted, "Landing stopped: its tests fail", needsYou: true)
        landings.refusal = "the Integrator's tab asks whether you trust its folder"
        desk.perform(.retry, record: record, service: service)
        await settle(desk)
        XCTAssertEqual(desk.answer(.retry, swarm: record.id), landings.refusal)
        landings.views[record.id] = landing(.halted, "Landing stopped: its tests fail again", minutes: 1, needsYou: true)
        service.landingChanged()
        XCTAssertEqual(desk.answer(.retry, swarm: record.id), landings.refusal, "it still needs you")

        landings.duringRetry = { XCTAssertNil(desk.answer(.retry, swarm: record.id), "a new Retry has started") }
        desk.perform(.retry, record: record, service: service)
        desk.perform(.retry, record: record, service: service)
        await settle(desk)
        XCTAssertEqual(landings.retried.count, 2, "one at a time")
        landings.views[record.id] = landing(.testing, "Landing wave 2 · running tests")
        service.landingChanged()
        XCTAssertNil(desk.answer(.retry, swarm: record.id))
    }

    func testTheAnswerForABranchThatNothingLandsStays() async {
        var record = record(.stopped)
        record.stopCause = .byHand
        let (service, landings, desk) = desk(record)
        landings.refusal = "another swarm runs this intake"
        desk.perform(.land, record: record, service: service)
        await settle(desk)
        XCTAssertEqual(landings.retried, [record.id])
        service.landingChanged()
        XCTAssertEqual(desk.answer(.land, swarm: record.id), landings.refusal)
    }

    func testALogThatIsGoneSaysSo() {
        let record = record()
        let (service, landings, desk) = desk(record)
        landings.logs[record.id] = URL(fileURLWithPath: "/tmp/log")
        var opened: [URL] = [], isThere = false
        desk.files = .init(exists: { _ in isThere }, open: { opened.append($0) }, reveal: { _ in })
        desk.perform(.showLog, record: record, service: service)
        XCTAssertEqual(opened, [])
        XCTAssertEqual(desk.answer(.showLog, swarm: record.id), "The log is gone")
        isThere = true
        desk.perform(.showLog, record: record, service: service)
        XCTAssertEqual(opened, [URL(fileURLWithPath: "/tmp/log")])
        XCTAssertNil(desk.answer(.showLog, swarm: record.id))
    }

    /// Each answer takes a line, and in a low window the branch's line was pushed out of view.
    func testOnlyTheNewestAnswerShows() async {
        let record = record()
        let (service, landings, desk) = desk(record)
        landings.views[record.id] = landing(.halted, "Landing stopped", needsYou: true)
        landings.logs[record.id] = URL(fileURLWithPath: "/tmp/log")
        landings.refusal = "another landing has the turn"
        var isThere = false
        desk.files = .init(exists: { _ in isThere }, open: { _ in }, reveal: { _ in })
        let buttons: [LaneCard.Action] = [.showLog, .retry]
        XCTAssertNil(desk.newestAnswer(to: buttons, swarm: record.id))
        desk.perform(.showLog, record: record, service: service)
        desk.perform(.retry, record: record, service: service)
        await settle(desk)
        XCTAssertEqual(desk.newestAnswer(to: buttons, swarm: record.id), .init(action: .retry, text: "another landing has the turn"))
        desk.perform(.showLog, record: record, service: service)
        XCTAssertEqual(desk.newestAnswer(to: buttons, swarm: record.id), .init(action: .showLog, text: "The log is gone"), "asked again")
        isThere = true
        desk.perform(.showLog, record: record, service: service)
        XCTAssertEqual(desk.newestAnswer(to: buttons, swarm: record.id)?.action, .retry, "it still stands")
        XCTAssertNil(desk.newestAnswer(to: [.showLog], swarm: record.id), "only for a button that is there")
    }

    func testAFolderThatIsGoneSaysSo() {
        let record = record(.stopped)
        let (service, _, desk) = desk(record)
        var shown: [String] = []
        desk.files = .init(exists: { _ in shown.isEmpty }, open: { _ in }, reveal: { shown.append($0.path) })
        desk.perform(.showFolder, record: record, service: service)
        XCTAssertEqual(shown, ["/p.fc/history-1a2b3c4d"])
        desk.perform(.showFolder, record: record, service: service)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(desk.answer(.showFolder, swarm: record.id), "The folder is gone")
    }

    func testSetUpThatCannotOpenSaysWhy() {
        let record = record(onBranch: false)
        let (service, _, desk) = desk(record)
        service.openLaneSettings = { _ in "The project's folder is gone" }
        desk.perform(.setUp, record: record, service: service)
        XCTAssertEqual(desk.answer(.setUp, swarm: record.id), "The project's folder is gone")
        service.openLaneSettings = { _ in nil }
        desk.perform(.setUp, record: record, service: service)
        XCTAssertNil(desk.answer(.setUp, swarm: record.id))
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
