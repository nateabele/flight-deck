import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

private final class NoHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

/// A `br` that answers `br list` / `br graph` from what the test last set.
private final class GraphRunner: FlywheelProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _list: String
    private var _graph = #"{"components":[]}"#
    init(_ list: String) { _list = list }
    func set(_ list: String) { lock.withLock { _list = list } }
    /// `br graph`'s `[dependent, dependency]` pairs.
    func setEdges(_ pairs: [(String, String)]) {
        let edges = pairs.map { #"["\#($0.0)","\#($0.1)"]"# }.joined(separator: ",")
        lock.withLock { _graph = #"{"components":[{"edges":[\#(edges)]}]}"# }
    }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        lock.withLock {
            switch args.first {
            case "list": return (_list, 0)
            case "graph": return (_graph, 0)
            default: return ("", 127)
            }
        }
    }
}

/// A released intake's display status follows its tasks, live: Executing while any is open, Blocked
/// on br's `blocked` or an agent's declared block, Completed only when every one is closed. The raw
/// `IntakeState` is never touched.
@MainActor
final class IntakeExecutionStatusTests: XCTestCase {
    private var root: URL!
    private var project: URL!
    private var store: URL!
    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeExecutionStatusTests-\(UUID())", isDirectory: true)
        project = root.appendingPathComponent("project", isDirectory: true)
        store = project.appendingPathComponent(".beads/issues.jsonl")
        try? FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: store.path, contents: Data())
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private static func list(_ one: String, _ two: String) -> String {
        #"{"issues":[{"id":"fd-1","title":"First","status":"\#(one)"},{"id":"fd-2","title":"Second","status":"\#(two)"},"#
            + #"{"id":"other","title":"Not ours","status":"open"}]}"#
    }

    private func touchStore() throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(.random(in: 5...50))],
                                              ofItemAtPath: store.path)
    }

    private func released(_ state: IntakeState = .released, tasks: [String: String] = ["n1": "fd-1", "n2": "fd-2"]) throws -> UUID {
        var i = Intake(projectPath: project.path, intent: "Self-hosted mini-app platform")
        i.state = state
        i.release = ReleaseRecord(releasedAt: Date(timeIntervalSince1970: 1_800_000_000), appliedSteps: 4, idMap: tasks)
        try IntakeStore(root: root).save(i)
        return i.id
    }

    private func service(_ br: GraphRunner, now: @escaping () -> Date = Date.init) -> IntakeService {
        IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: br,
                      triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"), clock: nil,
                      inject: { _, _, _, _ in true }, hasSession: { _, _ in false }, now: now)
    }

    /// One beat: the project watcher reads (it has no clock here), then the service folds the read in.
    private func beat(_ svc: IntakeService) async throws {
        svc.syncExecution()
        for watch in svc.executionWatches.values { await watch.watcher.drain() }
        svc.syncExecution()
    }

    /// Its last intake is archived, and Run Ready Tasks may still claim what waits for the lane's code.
    func testAProjectThatKeepsALaneIsReadWithoutAnIntake() async throws {
        let svc = service(GraphRunner(Self.list("closed", "open")))
        try await beat(svc)
        XCTAssertNil(svc.projectGraph(project.path), "nobody needs it")
        svc.laneProjects = { [project] in [project!.path] }
        try await beat(svc)
        XCTAssertEqual(svc.projectGraph(project.path)?.beads["fd-2"]?.status, "open")
        let watcher = svc.executionWatches.values.first?.watcher
        try await beat(svc)
        XCTAssertTrue(watcher != nil && svc.executionWatches.values.first?.watcher === watcher, "one watcher, not one per beat")
        svc.laneProjects = { [] }
        try await beat(svc)
        XCTAssertNil(svc.projectGraph(project.path))
    }

    private func execution(_ svc: IntakeService, _ id: UUID) -> IntakeDisplayStatus.Execution? {
        svc.displayStatus(svc.intake(id)!).execution
    }

    func testBeforeAnyReadAReleasedIntakeIsExecutingNeverCompleted() throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("closed", "closed")))
        XCTAssertEqual(execution(svc, id), .executing)
        XCTAssertNil(svc.displayStatus(svc.intake(id)!).done)
    }

    func testTheStatusFollowsTheTasksFromOpenToCompleted() async throws {
        let id = try released()
        let br = GraphRunner(Self.list("open", "open"))
        let svc = service(br)
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)
        XCTAssertEqual(svc.displayStatus(svc.intake(id)!).done, 0)

        br.set(Self.list("closed", "in_progress"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)
        XCTAssertEqual(svc.displayStatus(svc.intake(id)!).done, 1)

        br.set(Self.list("closed", "closed"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .completed)
        XCTAssertEqual(svc.intake(id)?.state, .released, "the persisted state is the planner's, and does not move")
    }

    /// On every surface at once: the Mac's status and attention, the phone's row and its review.
    func testALandingKeepsAnIntakeFromReadingCompleted() async throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("closed", "closed")))
        var landing: IntakeLanding? = .open(needsYou: false)
        svc.landing = { [project] in $0 == project!.path && $1 == id ? landing : nil }
        func wire() async throws -> (WireIntakeSummary, WireReleaseReview) {
            let i = try XCTUnwrap(svc.intake(id))
            return (try XCTUnwrap(IntakeSummaryProjection.summaries(for: [i], service: svc).first), try await svc.phoneReview(id).get())
        }
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .landing)
        XCTAssertEqual(svc.executionAttention, [])
        var (row, review) = try await wire()
        XCTAssertEqual([row.execution, review.execution], ["landing", "landing"])
        XCTAssertEqual([row.landingNeedsYou, review.landingNeedsYou], [false, false])
        XCTAssertFalse(row.needsAttention)

        landing = .open(needsYou: true)
        try await beat(svc)
        XCTAssertEqual(svc.executionAttention, [id])
        (row, review) = try await wire()
        XCTAssertEqual([row.landingNeedsYou, review.landingNeedsYou], [true, true])
        XCTAssertTrue(row.needsAttention)

        landing = nil
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .completed)
        (row, review) = try await wire()
        XCTAssertNil(row.landingNeedsYou)
        XCTAssertNil(review.landingNeedsYou)
    }

    func testBrBlockedStatusBlocksAndAReopenedTaskUnCompletes() async throws {
        let id = try released()
        let br = GraphRunner(Self.list("closed", "blocked"))
        let svc = service(br)
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .blocked)

        br.set(Self.list("closed", "closed"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .completed)

        br.set(Self.list("closed", "open"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)
    }

    /// Nothing running and every open task behind a task outside the intake that br has `deferred`
    /// (an edge added after release): Waiting, not Executing. A task in progress, or the gate
    /// closing, puts it back to Executing.
    func testOpenTasksBehindADeferredOutsideTaskReadWaiting() async throws {
        func list(_ one: String, _ two: String, gate: String) -> String {
            Self.list(one, two).dropLast(2) + #",{"id":"gate","title":"Sign-off","status":"\#(gate)"}]}"#
        }
        let id = try released()
        let br = GraphRunner(list("closed", "open", gate: "deferred"))
        br.setEdges([("fd-2", "gate")])
        let svc = service(br)
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .waiting)
        XCTAssertEqual(svc.displayStatus(svc.intake(id)!).done, 1)
        XCTAssertEqual(svc.displayStatus(svc.intake(id)!).waitingOn, ["Sign-off"], "names the outside task by its title")

        br.set(list("closed", "in_progress", gate: "deferred"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)

        br.set(list("closed", "open", gate: "deferred"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .waiting)

        br.set(list("closed", "open", gate: "closed"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing, "the gate closed: the task is ready")
    }

    func testASwarmAgentsDeclaredBlockBlocksUntilItClears() async throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("in_progress", "open")))
        var blockers: [String: TaskBlocker] = [:]
        svc.phoneBlockers = { _ in blockers }
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)

        blockers["fd-1"] = TaskBlocker(task: "fd-1", session: UUID(), agentName: "PinkPelican", summary: "Need a key", form: nil, since: nil)
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .blocked)

        blockers = [:]
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)
    }

    /// Two intakes in one project each read their own swarm: one paused by hand does not pause the
    /// other, whose agent is working.
    func testAnIntakeReadsItsOwnSwarmNotTheProjects() async throws {
        let a = try released(tasks: ["n1": "fd-1"])
        let b = try released(tasks: ["n1": "fd-2"])
        let svc = service(GraphRunner(Self.list("open", "in_progress")))
        svc.swarmView = { id in
            id == a ? IntakeSwarmView(pause: .byHand) : id == b ? IntakeSwarmView(active: ["fd-2"]) : nil
        }
        try await beat(svc)
        XCTAssertEqual(execution(svc, a), .paused)
        XCTAssertEqual(execution(svc, b), .executing)
        XCTAssertFalse(svc.needsAttention(svc.intake(a)!), "a pause the human made is their own choice")
        XCTAssertFalse(svc.needsAttention(svc.intake(b)!))
    }

    /// A swarm that paused itself (a restart, failing launches) needs the human only once it has
    /// stayed paused for 30 minutes.
    func testASystemPauseNeedsYouAfter30Minutes() async throws {
        let id = try released()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        var now = since
        let svc = service(GraphRunner(Self.list("closed", "open")), now: { now })
        svc.swarmView = { _ in IntakeSwarmView(pause: .system(banner: "Swarm paused after restart · Resume", since: since)) }
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .paused)
        now = since + 1_799
        XCTAssertFalse(svc.needsAttention(svc.intake(id)!))
        now = since + 1_800
        XCTAssertTrue(svc.needsAttention(svc.intake(id)!))
        XCTAssertEqual(svc.attentionCount(forProject: project.path), 1)
    }

    /// The detail header and the rail are told "needs you" by the service, which publishes when only
    /// the clock crossed a deadline: their own inputs change, so they redraw.
    func testCrossingADeadlinePublishesTheNeedsYouSet() async throws {
        let id = try released()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        var now = since
        let svc = service(GraphRunner(Self.list("closed", "open")), now: { now })
        svc.swarmView = { _ in IntakeSwarmView(pause: .system(banner: "Swarm paused after restart · Resume", since: since)) }
        try await beat(svc)
        XCTAssertFalse(svc.executionAttention.contains(id))
        var published = 0
        let sink = svc.objectWillChange.sink { _ in published += 1 }
        now = since + 1_799
        svc.syncExecution()
        XCTAssertEqual(published, 0)
        now = since + 1_800
        svc.syncExecution()
        XCTAssertTrue(svc.executionAttention.contains(id))
        XCTAssertEqual(published, 1, "only the clock moved, and it still publishes")
        sink.cancel()
    }

    func testUnstaffedNeedsYou() async throws {
        let id = try released()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let svc = service(GraphRunner(Self.list("closed", "open")), now: { now })
        svc.swarmView = { _ in IntakeSwarmView(runnable: true, unstaffedSince: now - 300) }
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .unstaffed)
        XCTAssertTrue(svc.needsAttention(svc.intake(id)!))
    }

    /// An open task an unmet need blocks waits on the human.
    func testANeedOnAnOpenTaskIsWaitingOnYou() async throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("closed", "open")))
        svc.swarmView = { _ in IntakeSwarmView(runnable: true) }
        svc.needTasks = { _ in ["fd-2"] }
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .waitingOnYou)
        XCTAssertTrue(svc.needsAttention(svc.intake(id)!))
    }

    /// A finished intake needs nothing, however its swarm stopped.
    func testACompletedIntakeIgnoresAPausedSwarm() async throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("closed", "closed")))
        svc.swarmView = { _ in IntakeSwarmView(pause: .system(banner: "Swarm paused after restart · Resume", since: .distantPast)) }
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .completed)
        XCTAssertFalse(svc.needsAttention(svc.intake(id)!))
    }

    func testABlockOnAnotherIntakesTaskDoesNotBlockThisOne() async throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("open", "open")))
        svc.phoneBlockers = { _ in ["other": TaskBlocker(task: "other", session: UUID(), agentName: "A", summary: "s", form: nil, since: nil)] }
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)
    }

    func testAPartialReleaseFollowsTheTasksThatLanded() async throws {
        let id = try released(.partiallyReleased, tasks: ["n1": "fd-1"])
        let br = GraphRunner(Self.list("open", "open"))
        let svc = service(br)
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .executing)
        XCTAssertTrue(svc.displayStatus(svc.intake(id)!).isPartial)

        br.set(Self.list("closed", "open"))
        try touchStore()
        try await beat(svc)
        XCTAssertEqual(execution(svc, id), .completed, "fd-2 never landed with this release")
        XCTAssertTrue(svc.displayStatus(svc.intake(id)!).isPartial)
    }

    func testABeatThatLearnsNothingPublishesNothing() async throws {
        _ = try released()
        let svc = service(GraphRunner(Self.list("open", "open")))
        var published = 0
        let sink = svc.$executionReads.dropFirst().sink { _ in published += 1 }
        try await beat(svc)
        try await beat(svc)
        XCTAssertEqual(published, 2, "the unread entry, then the read one; a beat that learns nothing publishes nothing")
        sink.cancel()
    }

    func testAnIntakeWithNoTasksOrNotReleasedIsNotWatched() async throws {
        _ = try released(.partiallyReleased, tasks: [:])
        var review = Intake(projectPath: project.path, intent: "still planning")
        review.state = .review
        try IntakeStore(root: root).save(review)
        let svc = service(GraphRunner(Self.list("open", "open")))
        try await beat(svc)
        XCTAssertTrue(svc.executionWatches.isEmpty)
        XCTAssertTrue(svc.executionReads.isEmpty)
        XCTAssertNil(svc.displayStatus(svc.intake(review.id)!).execution)
    }

    func testArchivingAnIntakeStopsWatchingItAndTheDismissPathStillWorks() async throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("closed", "closed")))
        try await beat(svc)
        XCTAssertEqual(svc.executionWatches.count, 1)
        XCTAssertTrue(svc.archive(id, inProject: project.path))
        try await beat(svc)
        XCTAssertTrue(svc.executionWatches.isEmpty)
        XCTAssertNil(svc.executionReads[id])
        XCTAssertEqual(svc.intake(id)?.state, .released)
    }

    func testThePhoneSummaryAndReviewCarryTheStatusBesideTheRawState() async throws {
        let id = try released()
        let svc = service(GraphRunner(Self.list("closed", "blocked")))
        try await beat(svc)
        let i = try XCTUnwrap(svc.intake(id))
        let wire = IntakeSummaryProjection.summary(i, tape: nil, seats: nil, needsAttention: false, status: svc.displayStatus(i))
        XCTAssertEqual(wire.state, "released")
        XCTAssertEqual(wire.execution, "blocked")
        XCTAssertEqual(wire.releasedTasksDone, 1)
        XCTAssertEqual(wire.releasedTaskCount, 2)
        XCTAssertEqual(IntakeSummaryProjection.summaries(for: [i], service: svc).first?.execution, "blocked")
    }

    func testAReleasedSummaryWithNoStatusSaysExecutingNotDone() throws {
        let id = try released()
        let svc = service(GraphRunner(""))
        let wire = IntakeSummaryProjection.summary(try XCTUnwrap(svc.intake(id)), tape: nil, seats: nil, needsAttention: false)
        XCTAssertEqual(wire.execution, "executing")
        XCTAssertNil(wire.releasedTasksDone)
    }

    func testOtherStatesCarryNoExecution() throws {
        var i = Intake(projectPath: "/p", intent: "x")
        i.state = .review
        XCTAssertNil(IntakeSummaryProjection.summary(i, tape: nil, seats: nil, needsAttention: true).execution)
    }
}
