import IntakeKit
import XCTest
@testable import FlightDeck

/// Where a swarm works, rule by rule, and the two answers a lane must get right on its own: whether its
/// work has landed, and that nobody touches one worktree from two sides.
@MainActor
final class LaneKeeperTests: XCTestCase {
    private var rig: LaneRig!
    private var keeper: LaneKeeper { rig.service.laneKeeper! }
    private let intake = UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000001")!

    override func setUp() async throws {
        rig = try LaneRig()
        try await rig.start()
    }
    override func tearDown() async throws { rig.remove() }

    private func record(_ state: SwarmState = .running, intake: UUID? = UUID(), index: Int? = nil, made: Bool = false) -> SwarmRecord {
        var record = rig.rig.record(filter: intake.map { .intake(id: $0, tasks: []) } ?? .allReady, state: state)
        record.project = rig.project
        if let index {
            record.lane = .branch(name: "fc/old-\(index)", worktree: rig.root.path + "/repo.fc/old-\(index)")
            record.laneIndex = index
            record.laneMade = made
        }
        return record
    }

    private func choose(_ others: [SwarmRecord] = [], previous: SwarmRecord? = nil, intake: UUID?? = nil) -> LaneKeeper.Choice {
        keeper.choose(project: rig.project, intake: intake ?? self.intake, title: "Über History!", others: others, previous: previous)
    }

    private var own: LaneKeeper.Choice {
        .branch(name: "fc/uber-history-1a2b3c4d", worktree: rig.root.path + "/repo.fc/uber-history-1a2b3c4d", index: 1)
    }

    // MARK: The rules

    func testAnIntakesLastBranchIsTakenAgain() throws {
        let previous = record(.stopped, index: 3, made: true)
        try FileManager.default.createDirectory(atPath: previous.checkout, withIntermediateDirectories: true)
        let same = LaneKeeper.Choice.branch(name: "fc/old-3", worktree: previous.checkout, index: 3)
        XCTAssertEqual(choose(previous: previous), same, "also when no other swarm is live")
        rig.readiness = .notSetUp
        XCTAssertEqual(choose([record()], previous: previous), same)
    }

    /// Its branch may have commits that are nowhere else.
    func testABranchWhoseFolderWasDeletedIsTakenAgain() {
        let previous = record(.stopped, index: 3, made: true)
        XCTAssertEqual(choose(previous: previous), .branch(name: "fc/old-3", worktree: previous.checkout, index: 3))
    }

    func testARemovedLaneIsNotTakenAgain() {
        let previous = record(.stopped, index: 3)
        XCTAssertEqual(choose(previous: previous), .main(note: nil))
        XCTAssertEqual(choose([record()], previous: previous), own)
    }

    /// Their uncommitted edits are there.
    func testAgentsThatHoldTasksInMainKeepTheirSwarmThere() {
        var previous = record(.stopped)
        previous.agents = [rig.rig.agent("BlueLake", state: .done, task: "t")]
        XCTAssertEqual(choose([record()], previous: previous), .main(note: nil))
        previous.agents[0].task = nil
        XCTAssertEqual(choose([record()], previous: previous), own)
    }

    func testTheOnlyLiveSwarmTakesMain() {
        XCTAssertEqual(choose(), .main(note: nil))
        XCTAssertEqual(choose([record(.stopped), record(.stopped, index: 1, made: true)]), .main(note: nil))
        XCTAssertEqual(rig.settingsAsked, 0, "the settings are a file in the repository")
    }

    func testRunReadyTasksTakesMain() { XCTAssertEqual(choose([record()], intake: .some(nil)), .main(note: nil)) }

    func testASecondSwarmTakesABranchBesideALiveOneInAnyState() {
        for state in [SwarmState.running, .paused, .idle, .draining] { XCTAssertEqual(choose([record(state)]), own, "\(state)") }
        XCTAssertEqual(choose([record(intake: nil)]), own, "Run Ready Tasks is a swarm too")
    }

    func testAProjectThatIsNotReadySharesMainAndSaysWhy() {
        for (readiness, note) in [
            (LaneReadiness.notSetUp, "separate branches are not set up for this project"),
            (.needsApproval(LaneSettings(gate: "x")), "the commands for separate branches wait for your approval"),
            (.invalid("lanes.json could not be read"), "the settings for separate branches cannot be used: lanes.json could not be read"),
        ] {
            rig.readiness = readiness
            XCTAssertEqual(choose([record()]), .main(note: note))
        }
    }

    func testTwoLanesNeverShareAnIndex() {
        func index(_ others: [SwarmRecord], _ previous: SwarmRecord? = nil) -> Int? {
            guard case .branch(_, _, let index) = choose(others, previous: previous) else { return nil }
            return index
        }
        XCTAssertEqual(index([record(index: 1), record(index: 2)]), 3, "also while those are being made")
        XCTAssertEqual(index([record(), record(index: 2)]), 1, "the lowest that is free")
        XCTAssertEqual(index([record(), record(.stopped, index: 1, made: true)]), 2, "a lane that was kept may come back")
        XCTAssertEqual(index([record(), record(.stopped, index: 1)]), 1, "one that was removed does not")
        XCTAssertEqual(index([record(index: 3)], record(.stopped, index: 3, made: true)), 1, "and one that comes back gives way")
    }

    // MARK: Making and removing

    /// The setup command may have changed since it was approved.
    func testNoSetupCommandRunsWithoutApproval() async {
        var lane = record(index: 1)
        lane.project = rig.project
        let settings = LaneSettings(setup: "make", gate: "true")
        rig.readiness = .needsApproval(settings)
        let refused = await keeper.prepare(lane)
        XCTAssertEqual(refused, .failure(.init(why: "its setup and test commands wait for your approval")))
        XCTAssertFalse(rig.exists(lane.checkout))
        rig.readiness = .ready(settings)
        let made = await keeper.prepare(lane)
        XCTAssertEqual(made, .success(()))
        XCTAssertEqual(rig.setup.started.map(\.command), ["make"])
        XCTAssertEqual(rig.setup.started.map(\.lane), [lane.laneRef])
    }

    func testTheSetupCommandKnowsItsLane() async throws {
        let gates = GateRunner(root: rig.root.appendingPathComponent("runs"), shell: "/bin/sh")
        let setup = LaneKeeper.Setup.live(gates: gates, environment: { ["PATH": "/usr/bin:/bin"] })
        let run = try await setup.start("echo lane $FLIGHT_DECK_LANE_INDEX in $(basename \"$PWD\")", LaneRef(branch: "fc/x", worktree: rig.project, index: 4))
        while setup.state(run) == .running { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(setup.state(run), .finished(0))
        XCTAssertEqual(try String(contentsOf: setup.log(run), encoding: .utf8), "lane 4 in repo\n")
    }

    /// Two controllers of one swarm can ask, when the swarm's parts are built again.
    func testTwoCallsForOneSwarmMakeOneWorktree() async {
        rig.readiness = .ready(LaneSettings(setup: "make", gate: "true"))
        let lane = record(index: 1)
        async let first = keeper.prepare(lane)
        async let second = keeper.prepare(lane)
        let results = await [first, second]
        XCTAssertEqual(results, [.success(()), .success(())])
        XCTAssertEqual(rig.setup.started.count, 1)
        XCTAssertEqual(rig.runner.calls.filter { $0.prefix(2) == ["worktree", "add"] }.count, 1)
    }

    func testOnlyWorkThatMainHasMayGo() async throws {
        let lane = record(index: 1)
        _ = await keeper.prepare(lane)
        var unlanded = await keeper.hasUnlandedWork(lane)
        XCTAssertFalse(unlanded, "it has nothing of its own")
        try await rig.commit("work", in: lane.checkout)
        unlanded = await keeper.hasUnlandedWork(lane)
        XCTAssertTrue(unlanded)
        let kept = await keeper.retire(lane, main: "main")
        XCTAssertEqual(kept, .kept("it has commits that are not on main"))
        XCTAssertTrue(rig.exists(lane.checkout))
        try await rig.git("merge", "-q", "fc/old-1", in: rig.project)
        unlanded = await keeper.hasUnlandedWork(lane)
        XCTAssertFalse(unlanded)
        try FileManager.default.moveItem(atPath: rig.project + "/.git", toPath: rig.project + "/away")
        unlanded = await keeper.hasUnlandedWork(lane)
        XCTAssertTrue(unlanded, "git could not say")
    }
}

/// `Void` is not `Equatable`, so neither is the result.
private func XCTAssertEqual(_ a: Result<Void, LaneKeeper.Failure>, _ b: Result<Void, LaneKeeper.Failure>, line: UInt = #line) {
    XCTAssertEqual([a], [b], line: line)
}
private func XCTAssertEqual(_ a: [Result<Void, LaneKeeper.Failure>], _ b: [Result<Void, LaneKeeper.Failure>], line: UInt = #line) {
    func why(_ result: Result<Void, LaneKeeper.Failure>) -> String? { if case .failure(let failure) = result { failure.why } else { nil } }
    XCTAssertEqual(a.map(why), b.map(why), line: line)
}
