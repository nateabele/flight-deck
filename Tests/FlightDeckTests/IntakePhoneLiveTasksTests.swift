import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

private final class NoHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

/// A `br` that answers `br list` / `br graph` from what the test last set, counting the reads.
private final class GraphRunner: FlywheelProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _list: String
    private var _reads = 0
    init(_ list: String) { _list = list }
    var reads: Int { lock.withLock { _reads } }
    func set(_ list: String) { lock.withLock { _list = list } }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        lock.withLock {
            switch args.first {
            case "list": _reads += 1; return (_list, 0)
            case "graph": return (#"{"components":[{"edges":[["fd-2","fd-1"]]}]}"#, 0)
            default: return ("", 127)
            }
        }
    }
}

/// A `br` whose reads never succeed: a store that does not answer.
private final class FailingRunner: FlywheelProcessRunner, @unchecked Sendable {
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 1) }
}

/// A released plan on the phone: its tasks read-only with their live status, holder and
/// swarm block, as the Mac's Tasks view draws them; the review tag that brings the phone back
/// when one of those moves; the lease that runs the watcher only while a phone asks; and the
/// reply to a blocked agent (`intake.blockerReply`).
@MainActor
final class IntakePhoneLiveTasksTests: XCTestCase {
    private var root: URL!
    private var project: URL!
    private var store: URL!
    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakePhoneLiveTasksTests-\(UUID())", isDirectory: true)
        project = root.appendingPathComponent("project", isDirectory: true)
        store = project.appendingPathComponent(".beads/issues.jsonl")
        try? FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: store.path, contents: Data())
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private static func list(_ first: String = #""status":"in_progress","assignee":"PinkPelican""#) -> String {
        #"{"issues":[{"id":"fd-1","title":"First",\#(first)},"# +
            #"{"id":"fd-2","title":"Second","status":"open"},{"id":"b1","title":"T b1","status":"open"}]}"#
    }

    /// The store moved, so the watcher's next beat reads again.
    private func touchStore() throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(.random(in: 5...50))],
                                              ofItemAtPath: store.path)
    }

    /// fd-1 (n1) and fd-2 (n2, waits on n1) released; b1 an existing task the plan edits.
    private func releasedIntake(state: IntakeState = .released) throws -> UUID {
        var i = Intake(projectPath: project.path, intent: "Self-hosted mini-app platform")
        i.state = state
        i.recommended = .bead
        i.chosenPreset = .bead
        i.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 1_800_000_000), ops: [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d", estimateMinutes: 25)),
            .createBead(NewBead(tempId: "n2", title: "Second", description: "d", estimateMinutes: 15)),
            .addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks),
            .editBead(id: "b1", set: FieldSet(title: "Edited b1"), pre: Precondition(status: "open", assignee: nil), delivery: nil),
        ])
        i.release = ReleaseRecord(releasedAt: Date(timeIntervalSince1970: 1_800_000_000), appliedSteps: 4,
                                  idMap: ["n1": "fd-1", "n2": "fd-2"])
        let intakes = IntakeStore(root: root)
        try intakes.save(i)
        let triage = intakes.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
        try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
        let graph = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "T b1", status: "open")])
        try IntakeJSON.encoder.encode(graph).write(to: triage.appendingPathComponent("graph.json"))
        return i.id
    }

    private func service(_ br: GraphRunner, clock: WatchClock? = nil, now: @escaping () -> Date = Date.init) -> IntakeService {
        IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: br,
                      triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"), clock: clock,
                      inject: { _, _, _, _ in true }, hasSession: { _, _ in false }, now: now)
    }

    private func read(_ svc: IntakeService, _ id: UUID, file: StaticString = #filePath, line: UInt = #line) async throws -> WireReleaseReview {
        switch await svc.phoneReview(id) {
        case .success(let review): return review
        case .failure(let refusal): XCTFail("refused: \(refusal.code)", file: file, line: line); throw refusal
        }
    }

    private func tag(_ svc: IntakeService, _ id: UUID) -> String? { svc.phoneReviewTag(svc.intake(id)!) }

    private static let etaNow = Date(timeIntervalSince1970: 1_800_001_000)

    /// fd-1 done after 31.6 minutes and fd-2 in progress for 18.9 (past its ~15m), as the coordinator
    /// would have simulated them at `cap` 2.
    private static let closedAndRunning = #"{"issues":[{"id":"fd-1","title":"First","status":"closed"},"#
        + #"{"id":"fd-2","title":"Second","status":"in_progress","assignee":"BlueOtter"},{"id":"b1","title":"T b1","status":"open"}]}"#

    private func etaSnapshot(_ svc: IntakeService, _ id: UUID) throws -> ETASnapshot {
        let live = ["fd-1": BeadSnapshot(id: "fd-1", title: "First", status: "closed"),
                    "fd-2": BeadSnapshot(id: "fd-2", title: "Second", status: "in_progress", assignee: "BlueOtter")]
        let set = try XCTUnwrap(svc.releasedTaskSet(id, graph: svc.phoneTriageGraph(id), live: live))
        let actuals = TaskActuals(byTask: [
            "fd-1": .init(closedMinutes: 31.6, isClosed: true),
            "fd-2": .init(closedMinutes: 0, runningSince: Self.etaNow.addingTimeInterval(-18.9 * 60)),
        ])
        let input = try XCTUnwrap(ProjectETA.input(set: set, released: true, cap: 2, ranking: [], overhead: 1,
                                                   elapsed: { actuals.elapsed($0, now: Self.etaNow) }))
        let result = ProjectETA.simulate(input, waves: Dictionary(uniqueKeysWithValues: set.nodes.map { ($0.id, $0.wave) }))
        return ETASnapshot(result: result, cap: 2, computedAt: Self.etaNow, etaAt: Self.etaNow.addingTimeInterval(result.makespan * 60),
                           paused: false, progress: WaveProgress.of(set), reestimatedAfterWave: 1, reestimating: false,
                           actuals: actuals, set: set, fallbacks: [])
    }

    private static let session = UUID()
    private static let form = BlockerForm(fields: [
        BlockerField(id: "retention", label: "Audit log retention", kind: .choice, options: ["1 year", "7 years"]),
        BlockerField(id: "stores", label: "Stores", kind: .multi, options: ["S3", "SQLite", "Postgres"]),
        BlockerField(id: "keySet", label: "I set the key", kind: .check),
        BlockerField(id: "region", label: "Region", kind: .text),
    ])
    private static func blocker(_ task: String = "fd-2", summary: String = "Need the audit retention period",
                                session: UUID = session, form: BlockerForm? = form) -> TaskBlocker {
        TaskBlocker(task: task, session: session, agentName: "PinkPelican", summary: summary, form: form,
                    since: Date(timeIntervalSince1970: 1_800_000_500))
    }

    // MARK: - read

    func testAReleasedIntakeReadsItsTasksWithLiveStatusHolderAndBlocker() async throws {
        let id = try releasedIntake()
        let br = GraphRunner(Self.list())
        let svc = service(br)
        svc.phoneBlockers = { _ in ["fd-2": Self.blocker()] }

        // Before the watcher's first read: the tasks, without live status, and no waiting.
        let first = try await read(svc, id)
        XCTAssertEqual(first.state, "released")
        XCTAssertEqual(Set(first.tasks.map(\.op)), [0, 1, 3])
        XCTAssertNil(first.progress, "nothing live to count yet")
        XCTAssertNil(first.tasks.first { $0.op == 0 }?.holder)
        XCTAssertEqual(br.reads, 0, "the read never spawns br itself")

        await svc.phoneWatches[id]?.watcher.drain()
        let review = try await read(svc, id)
        let n1 = try XCTUnwrap(review.tasks.first { $0.op == 0 })
        XCTAssertEqual(n1.status, "inProgress")
        XCTAssertEqual(n1.holder, "PinkPelican")
        XCTAssertEqual(n1.shownID, "fd-1")
        XCTAssertNil(n1.blocker)
        let n2 = try XCTUnwrap(review.tasks.first { $0.op == 1 })
        let block = try XCTUnwrap(n2.blocker)
        XCTAssertEqual(block.agentName, "PinkPelican")
        XCTAssertEqual(block.summary, "Need the audit retention period")
        XCTAssertEqual(block.since, Date(timeIntervalSince1970: 1_800_000_500))
        XCTAssertEqual(block.fields?.map(\.kind), ["choice", "multi", "check", "text"])
        XCTAssertEqual(block.fields?.first?.options, ["1 year", "7 years"])
        XCTAssertEqual(block.key, IntakeService.blockerKey(Self.blocker()))
        XCTAssertEqual(review.progress, "Released: 1 ready · 1 in progress · 1 blocked", "the released bar's words")
        XCTAssertFalse(review.canRelease)
        XCTAssertFalse(review.canSendBack)
    }

    /// The released review carries each row's estimate and what it has taken (elapsed and actual
    /// floored, as the Mac's badge shows them), and the swarm's ETA with its wave in display
    /// numbers; a Mac with no snapshot sends none.
    func testTheReleasedReviewCarriesEstimatesElapsedActualAndTheProjectEta() async throws {
        let id = try releasedIntake()
        let svc = service(GraphRunner(Self.closedAndRunning), now: { Self.etaNow })
        let none = try await read(svc, id)
        XCTAssertNil(none.projectETA)
        XCTAssertNil(none.waveSpans)

        let snapshot = try etaSnapshot(svc, id)
        svc.etaSnapshot = { $0 == id ? snapshot : nil }
        await svc.phoneWatches[id]?.watcher.drain()
        let review = try await read(svc, id)

        let n1 = try XCTUnwrap(review.tasks.first { $0.op == 0 })
        XCTAssertEqual(n1.status, "done")
        XCTAssertEqual(n1.estimateMinutes, 25)
        XCTAssertEqual(n1.actualMinutes, 31, "floored, as the Mac's badge")
        XCTAssertNil(n1.elapsedMinutes)
        XCTAssertNil(n1.overrun)
        let n2 = try XCTUnwrap(review.tasks.first { $0.op == 1 })
        XCTAssertEqual(n2.status, "inProgress")
        XCTAssertEqual(n2.estimateMinutes, 15)
        XCTAssertEqual(n2.elapsedMinutes, 18, "floored")
        XCTAssertEqual(n2.overrun, true)
        XCTAssertNil(n2.actualMinutes)
        let edit = try XCTUnwrap(review.tasks.first { $0.op == 3 })
        XCTAssertNil(edit.estimateMinutes, "an edit the plan makes is no swarm task")

        let eta = try XCTUnwrap(review.projectETA)
        XCTAssertEqual(eta.minutes, Int(snapshot.result.makespan.rounded()))
        XCTAssertEqual(eta.cap, 2)
        XCTAssertEqual(eta.etaAt, snapshot.etaAt)
        XCTAssertEqual(eta.paused, false)
        XCTAssertEqual(eta.currentWave, 2, "the planned wave, 1-based")
        XCTAssertEqual(eta.waveCount, 2)
        XCTAssertEqual(eta.reestimatedAfterWave, 1)
        XCTAssertEqual(eta.reestimating, false)
        XCTAssertEqual(review.waveSpans?.map(\.wave), snapshot.result.waveSpans.keys.sorted(), "0-based")
    }

    /// Once the swarm stops the coordinator drops its snapshot: a done task's actual still comes from
    /// the swarm's log, so the phone keeps "31m (est ~25m)". A running task has no swarm to count it.
    func testADoneTaskKeepsItsActualOnceTheSwarmStops() async throws {
        let id = try releasedIntake()
        let swarm = UUID()
        let svc = service(GraphRunner(Self.closedAndRunning), now: { Self.etaNow })
        svc.noteSwarmLaunched(id, swarm: swarm)
        let claim = Self.etaNow.addingTimeInterval(-3600)
        svc.swarmLogs = { ids in
            ids.map { $0 == swarm ? [SwarmLogEntry(at: claim, kind: .claim, task: "fd-1", session: UUID()),
                                     SwarmLogEntry(at: claim.addingTimeInterval(31.6 * 60), kind: .close, task: "fd-1"),
                                     SwarmLogEntry(at: claim.addingTimeInterval(32 * 60), kind: .claim, task: "fd-2", session: UUID())] : [] }
        }
        _ = try await read(svc, id)
        await svc.phoneWatches[id]?.watcher.drain()
        let review = try await read(svc, id)
        XCTAssertNil(review.projectETA, "no swarm, no project ETA")
        let n1 = try XCTUnwrap(review.tasks.first { $0.op == 0 })
        XCTAssertEqual(n1.status, "done")
        XCTAssertEqual(n1.actualMinutes, 31)
        XCTAssertEqual(n1.estimateMinutes, 25)
        let n2 = try XCTUnwrap(review.tasks.first { $0.op == 1 })
        XCTAssertNil(n2.elapsedMinutes)
        XCTAssertNil(n2.actualMinutes)
    }

    func testTheReleasedEtagMovesWhenTheEtaChanges() async throws {
        let id = try releasedIntake()
        let svc = service(GraphRunner(Self.closedAndRunning), now: { Self.etaNow })
        var snapshot: ETASnapshot?
        svc.etaSnapshot = { _ in snapshot }
        _ = tag(svc, id)
        await svc.phoneWatches[id]?.watcher.drain()
        let none = try XCTUnwrap(tag(svc, id))

        let first = try etaSnapshot(svc, id)
        snapshot = first
        let withEta = try XCTUnwrap(tag(svc, id))
        XCTAssertNotEqual(withEta, none, "an ETA appearing is news")

        var later = first
        later.computedAt = first.computedAt.addingTimeInterval(600)
        snapshot = later
        XCTAssertEqual(tag(svc, id), withEta, "a clock tick alone moves nothing")

        snapshot = first.with(reestimating: true, reestimatedAfterWave: 1)
        let running = try XCTUnwrap(tag(svc, id))
        XCTAssertNotEqual(running, withEta, "a re-estimate starting is news")
        snapshot = nil
        XCTAssertEqual(tag(svc, id), none)
    }

    func testTheReleasedTagMovesWithALiveStatusOrABlockAndNotOtherwise() async throws {
        let id = try releasedIntake()
        let br = GraphRunner(Self.list())
        let svc = service(br)
        var blocks: [String: TaskBlocker] = [:]
        svc.phoneBlockers = { _ in blocks }

        let unread = try XCTUnwrap(tag(svc, id))
        await svc.phoneWatches[id]?.watcher.drain()
        let read = try XCTUnwrap(tag(svc, id))
        XCTAssertNotEqual(unread, read, "the first read landing is news")
        XCTAssertEqual(tag(svc, id), read, "stable while nothing changes")

        await svc.phoneWatches[id]?.watcher.drain()
        XCTAssertEqual(tag(svc, id), read, "a beat that read nothing moves nothing")

        br.set(Self.list(#""status":"closed","assignee":"PinkPelican""#))
        try touchStore()
        await svc.phoneWatches[id]?.watcher.drain()
        let closed = try XCTUnwrap(tag(svc, id))
        XCTAssertNotEqual(closed, read, "a live status moved")

        blocks = ["fd-other": Self.blocker("fd-other")]
        XCTAssertEqual(tag(svc, id), closed, "a block on another plan's task is not this plan's news")
        blocks = ["fd-2": Self.blocker()]
        let blocked = try XCTUnwrap(tag(svc, id))
        XCTAssertNotEqual(blocked, closed)
        blocks = ["fd-2": Self.blocker(summary: "Now which region?")]
        XCTAssertNotEqual(tag(svc, id), blocked, "a new BLOCKED: line is a new block")
        blocks = [:]
        XCTAssertEqual(tag(svc, id), closed, "the block cleared")
    }

    // MARK: - lease

    func testThePhoneLeaseStartsTheWatcherOnTheFirstAskAndStopsItWhenAsksStop() throws {
        let id = try releasedIntake()
        let review = try releasedIntake(state: .review)
        let clock = WatchClock(appIsActive: { false })
        var t = Date(timeIntervalSince1970: 2_000_000_000)
        let svc = service(GraphRunner(Self.list()), clock: clock, now: { t })
        defer { for watch in svc.phoneWatches.values { watch.watcher.stop() } }

        XCTAssertNil(svc.phoneWatches[id])
        _ = tag(svc, review)
        XCTAssertTrue(svc.phoneWatches.isEmpty, "an intake in review has nothing live to watch")

        _ = IntakeDetailProjection.detail(id, project: UUID(), service: svc, servedAt: t)
        let watcher = try XCTUnwrap(svc.phoneWatches[id]?.watcher, "the detail poll starts it")
        XCTAssertTrue(clock.isRegistered(watcher))
        XCTAssertTrue(clock.isRegistered(svc.phoneWatchSweeper))

        t += 10
        _ = tag(svc, id)
        XCTAssertTrue(svc.phoneWatches[id]?.watcher === watcher, "a renewal keeps the same watcher")
        t += IntakeService.phoneWatchIdle - 1
        svc.sweepPhoneWatches()
        XCTAssertNotNil(svc.phoneWatches[id], "asked within the idle time")

        t += 2
        svc.sweepPhoneWatches()
        XCTAssertNil(svc.phoneWatches[id])
        XCTAssertFalse(clock.isRegistered(watcher), "stopped")
        XCTAssertFalse(clock.isRegistered(svc.phoneWatchSweeper), "nothing left to sweep")

        _ = tag(svc, id)
        XCTAssertFalse(svc.phoneWatches[id]?.watcher === watcher, "the next ask starts a fresh one")
    }

    /// A phone back after the lease ended starts a new watcher, which has read nothing yet. The
    /// last read stands until it lands: the tag does not drop to "-" and send the phone back for
    /// a view with every created task Ready and no progress line.
    func testAReturnAfterTheLeaseEndedKeepsTheLastLiveRead() async throws {
        let id = try releasedIntake()
        var t = Date(timeIntervalSince1970: 2_000_000_000)
        let svc = service(GraphRunner(Self.list()), now: { t })
        _ = tag(svc, id)
        await svc.phoneWatches[id]?.watcher.drain()
        let read = try XCTUnwrap(tag(svc, id))
        let before = try await self.read(svc, id)

        t += IntakeService.phoneWatchIdle + 1
        svc.sweepPhoneWatches()
        XCTAssertNil(svc.phoneWatches[id], "the lease ended")

        XCTAssertEqual(tag(svc, id), read, "the new watcher has read nothing; the last read stands")
        XCTAssertNil(svc.phoneWatches[id]?.watcher.snapshots)
        let after = try await self.read(svc, id)
        XCTAssertEqual(after.tasks.first { $0.op == 0 }?.status, "inProgress")
        XCTAssertEqual(after.progress, before.progress)
        XCTAssertNotNil(after.progress)
    }

    /// Before any read a created task's status would be a guess (TaskSet calls it ready): none is sent.
    func testACreatedTaskHasNoStatusBeforeAnyRead() async throws {
        let id = try releasedIntake()
        let review = try await read(service(GraphRunner(Self.list())), id)
        XCTAssertNil(review.tasks.first { $0.op == 0 }?.status)
        XCTAssertNil(review.tasks.first { $0.op == 1 }?.status)
    }

    /// The triage graph never changes once released, so the detail poll does not re-read it.
    func testTheTriageGraphIsReadOnceForAReleasedIntake() async throws {
        let id = try releasedIntake()
        let svc = service(GraphRunner(Self.list()))
        _ = tag(svc, id)
        let graph = IntakeStore(root: root).directory(for: id).appendingPathComponent("triage/graph.json")
        try FileManager.default.removeItem(at: graph)
        let review = try await read(svc, id)
        XCTAssertEqual(review.tasks.first { $0.op == 3 }?.title, "T b1", "titled from the graph read once")
    }

    /// The same summary over a re-asked form is a different block: its key and the tag move with a
    /// field's label, kind or options, and a choice the form no longer offers is no answer.
    func testAReAskedFormIsANewBlockAndAStaleChoiceIsNoAnswer() throws {
        let id = try releasedIntake()
        let svc = service(GraphRunner(Self.list()))
        let reasked = BlockerForm(fields: [BlockerField(id: "retention", label: "Audit log retention", kind: .choice,
                                                        options: ["90 days", "1 year"])] + Self.form.fields.dropFirst())
        var blocks = ["fd-2": Self.blocker()]
        svc.phoneBlockers = { _ in blocks }
        let first = tag(svc, id)
        blocks = ["fd-2": Self.blocker(form: reasked)]
        XCTAssertNotEqual(tag(svc, id), first)
        XCTAssertNotEqual(IntakeService.blockerKey(Self.blocker(form: reasked)), IntakeService.blockerKey(Self.blocker()))
        let relabelled = BlockerForm(fields: [BlockerField(id: "retention", label: "Retention", kind: .choice,
                                                           options: ["1 year", "7 years"])])
        let original = BlockerForm(fields: [Self.form.fields[0]])
        XCTAssertNotEqual(IntakeService.blockerKey(Self.blocker(form: relabelled)), IntakeService.blockerKey(Self.blocker(form: original)))

        XCTAssertNil(IntakeService.blockerAnswers(["retention": ["7 years"]], form: reasked)["retention"],
                     "7 years is no longer offered")
        XCTAssertEqual(IntakeService.blockerAnswers(["retention": ["1 year"]], form: reasked)["retention"], .choice("1 year"))
        XCTAssertEqual(IntakeService.blockerAnswers(["stores": ["S3", "Oracle"]], form: Self.form)["stores"], .multi(["S3"]))
    }

    // MARK: - blocker reply

    func testABlockerReplySendsTheMacsWordsAndIsIdempotentPerToken() throws {
        let id = try releasedIntake()
        let svc = service(GraphRunner(Self.list()))
        var blocks = ["fd-2": Self.blocker()]
        svc.phoneBlockers = { _ in blocks }
        var sent: [(String, UUID)] = []
        svc.phoneSendBlockerReply = { text, session in sent.append((text, session)); return nil }

        let answers = ["retention": ["7 years"], "stores": ["SQLite", "S3"], "keySet": ["true"], "region": ["eu-west-1"],
                       "unknown": ["ignored"]]
        let token = UUID()
        let key = IntakeService.blockerKey(Self.blocker())
        XCTAssertNil(svc.phoneBlockerReply(id, token: token, task: "new:n2", blockerKey: key, answers: answers, note: "Use the EU bucket."))
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.1, Self.session)
        XCTAssertEqual(sent.first?.0, BlockerReply.text(
            summary: "Need the audit retention period", form: Self.form,
            answers: ["retention": .choice("7 years"), "stores": .multi(["S3", "SQLite"]), "keySet": .check(true),
                      "region": .text("eu-west-1")],
            note: "Use the EU bucket."))

        // The swarm clears the block once the reply is on its way; the lost-ack retry is acked.
        blocks = [:]
        XCTAssertNil(svc.phoneBlockerReply(id, token: token, task: "new:n2", blockerKey: key, answers: answers, note: "Use the EU bucket."))
        XCTAssertEqual(sent.count, 1, "never typed twice")
    }

    func testABlockerReplyRefusesABlockThatIsOverOrChanged() throws {
        let id = try releasedIntake()
        let review = try releasedIntake(state: .review)
        let svc = service(GraphRunner(Self.list()))
        var blocks = ["fd-2": Self.blocker()]
        svc.phoneBlockers = { _ in blocks }
        var sent = 0
        var failure: String?
        svc.phoneSendBlockerReply = { _, _ in sent += 1; return failure }
        let key = IntakeService.blockerKey(Self.blocker())

        XCTAssertEqual(svc.phoneBlockerReply(id, token: UUID(), task: "new:n1", blockerKey: key, answers: [:], note: "x"),
                       "not_blocked", "that task is not blocked")
        XCTAssertEqual(svc.phoneBlockerReply(id, token: UUID(), task: "fd-2", blockerKey: "stale", answers: [:], note: "x"),
                       "not_blocked", "the block changed since the phone read it")
        blocks = ["fd-2": Self.blocker(session: UUID())]
        XCTAssertEqual(svc.phoneBlockerReply(id, token: UUID(), task: "fd-2", blockerKey: key, answers: [:], note: "x"),
                       "not_blocked", "another agent holds the task now")
        XCTAssertEqual(svc.phoneBlockerReply(review, token: UUID(), task: "fd-2", blockerKey: key, answers: [:], note: "x"),
                       "not_blocked", "not released")
        XCTAssertEqual(svc.phoneBlockerReply(UUID(), token: UUID(), task: "fd-2", blockerKey: key, answers: [:], note: "x"),
                       "unknown_intake")
        XCTAssertEqual(sent, 0)

        blocks = ["fd-2": Self.blocker()]
        XCTAssertEqual(svc.phoneBlockerReply(id, token: UUID(), task: "fd-2", blockerKey: key, answers: ["keySet": []], note: "  "),
                       RoundsRefusal.prefix + "There is nothing to send.")
        failure = "The agent's tab is closed."
        let token = UUID()
        XCTAssertEqual(svc.phoneBlockerReply(id, token: token, task: "fd-2", blockerKey: key, answers: [:], note: "Go ahead"),
                       RoundsRefusal.prefix + "The agent's tab is closed.")
        failure = nil
        XCTAssertNil(svc.phoneBlockerReply(id, token: token, task: "fd-2", blockerKey: key, answers: [:], note: "Go ahead"),
                     "a refusal does not burn the token")
        XCTAssertEqual(sent, 2)
    }

    // MARK: - intake.tasks (fresh)

    /// The phone's path takes the lease and reads nothing itself: no `br` ran, and its tasks go
    /// without live status until the watcher's own read lands.
    func testThePhonesPathNeverReadsTheGraphItself() async throws {
        let id = try releasedIntake()
        let br = GraphRunner(Self.list())
        let svc = service(br)
        let review = try await read(svc, id)
        _ = tag(svc, id)
        XCTAssertEqual(br.reads, 0)
        XCTAssertNil(review.tasks.first { $0.op == 0 }?.status, "no live read yet: no word rather than a wrong one")
        XCTAssertNil(review.tasks.first { $0.op == 0 }?.holder)
    }

    func testATasksRequestWithoutFreshIsThePhonesRead() async throws {
        let id = try releasedIntake()
        let br = GraphRunner(Self.list())
        guard case .success(let tasks) = await service(br).phoneTasks(id, fresh: false) else { return XCTFail("no tasks") }
        XCTAssertNil(tasks.liveStatus)
        XCTAssertEqual(br.reads, 0)
        XCTAssertNil(tasks.review.tasks.first { $0.op == 0 }?.holder)
    }

    /// The first request after a lapse: with `fresh` it starts the watcher and answers after its read.
    func testFreshStartsTheWatcherAndAnswersAfterItsFirstRead() async throws {
        let id = try releasedIntake()
        let br = GraphRunner(Self.list())
        let svc = service(br)
        guard case .success(let tasks) = await svc.phoneTasks(id, fresh: true) else { return XCTFail("no tasks") }
        XCTAssertEqual(tasks.liveStatus, "fresh")
        XCTAssertEqual(br.reads, 1)
        let first = try XCTUnwrap(tasks.review.tasks.first { $0.op == 0 })
        XCTAssertEqual(first.status, "inProgress")
        XCTAssertEqual(first.holder, "PinkPelican")
        XCTAssertNotNil(svc.phoneWatches[id], "the lease is the phone's, renewed and swept the same way")
        // A second ask finds the watcher already read: no wait, no second read.
        guard case .success(let again) = await svc.phoneTasks(id, fresh: true) else { return XCTFail("no tasks") }
        XCTAssertEqual(again.liveStatus, "fresh")
        XCTAssertEqual(br.reads, 1)
    }

    func testFreshAnswersWithWhatItHasWhenTheStoreDoesNotAnswerInTime() async throws {
        let id = try releasedIntake()
        let svc = IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: FailingRunner(),
                                triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"), clock: nil,
                                inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        guard case .success(let tasks) = await svc.phoneTasks(id, fresh: true, wait: .milliseconds(100)) else {
            return XCTFail("a timeout is an answer, not a refusal")
        }
        XCTAssertEqual(tasks.liveStatus, "stale")
        XCTAssertEqual(tasks.review.tasks.count, 3, "the plan's tasks all answer, with no live word")
        XCTAssertNil(tasks.review.tasks.first { $0.op == 0 }?.holder)
    }

    func testTheReleasedTasksViewCarriesTheSwarmsETA() async throws {
        let id = try releasedIntake()
        let svc = service(GraphRunner(Self.closedAndRunning))
        svc.etaSnapshot = { _ in try? self.etaSnapshot(svc, id) }
        guard case .success(let tasks) = await svc.phoneTasks(id, fresh: true) else { return XCTFail("no tasks") }
        XCTAssertEqual(tasks.review.projectETA?.currentWave, 2)
        XCTAssertEqual(tasks.review.tasks.first { $0.op == 1 }?.status, "inProgress")
    }
}
