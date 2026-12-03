import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// A reader that serves canned threads, standing in for Stream A's on-disk store.
struct FakeThreadReader: ThreadStoreReading {
    var records: [ThreadRecord] = []
    var turnsByThread: [ThreadID: [ThreadTurn]] = [:]
    var diffsByThread: [ThreadID: [ThreadDiff]] = [:]
    func threads() -> [ThreadRecord] { records }
    func turns(_ id: ThreadID) -> [ThreadTurn] { turnsByThread[id] ?? [] }
    func diffs(_ id: ThreadID) -> [ThreadDiff] { diffsByThread[id] ?? [] }
    var live: [ThreadID: SeatActivity] = [:]
    func activity(_ id: ThreadID) -> String? { nil }
    func liveActivity(_ id: ThreadID) -> SeatActivity? { live[id] }
}

/// What the phone is told about threads: summaries with counts and an excerpt, pending diffs
/// placed by block, the needs-you count, and the on-demand page.
final class IntakeThreadProjectionTests: XCTestCase {
    private let markdown = "# Plan\n\nThe first paragraph.\n\nWe ship on Friday.\n\nLast words."
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ id: ThreadID, status: ThreadStatus, quote: String? = nil) -> ThreadRecord {
        ThreadRecord(id: id, title: "Why Friday?",
                     anchor: quote.map { ThreadAnchor(note: NoteAnchor(checkpoint: 3, quote: $0, section: "Plan")) } ?? .wholePlan,
                     status: status, agent: .codex, model: "m", effort: "high", followsCheckpoint: 3, createdAt: date)
    }

    private func turn(_ seq: Int, reply: String? = nil, actions: [ThreadAction] = []) -> ThreadTurn {
        ThreadTurn(seq: seq, messageID: "m\(seq)", you: seq == 1 ? "why?" : nil, reply: reply, actions: actions,
                   checkpoint: 3, startedAt: date, endedAt: date)
    }

    private func question() -> StructuredQuestion {
        StructuredQuestion(id: "q1", text: "Which day?", kind: .single,
                           options: [StructuredQuestion.Option(id: "fri", label: "Friday"), StructuredQuestion.Option(id: "mon", label: "Monday")])
    }

    private func fixture() -> (FakeThreadReader, ThreadID, ThreadID) {
        let a = ThreadID(), b = ThreadID()
        let diff = ThreadDiff(thread: a, turn: 2, checkpoint: 3, anchor: NoteAnchor(checkpoint: 3, quote: "We ship on Friday."),
                              old: "We ship on Friday.", new: "We ship on Monday.")
        var decided = diff; decided.id = UUID(); decided.state = .accepted
        var stale = diff; stale.id = UUID(); stale.state = .stale
        let reader = FakeThreadReader(
            records: [record(a, status: .needsYou, quote: "We ship on Friday."), record(b, status: .resolved)],
            turnsByThread: [a: [turn(1), turn(2, reply: "Monday is safer.\nBecause of the freeze.", actions: [.askQuestion(question())])],
                            b: [turn(1, reply: "Done.")]],
            diffsByThread: [a: [diff, decided, stale]])
        return (reader, a, b)
    }

    func testSummaryCarriesCountsExcerptAndAnchorBlock() {
        let (reader, a, _) = fixture()
        let blocks = PlanBlocks.split(markdown)
        let s = IntakeThreadProjection.threads(reader: reader, blocks: blocks).first { $0.id == a.raw }
        XCTAssertEqual(s?.status, "needsYou")
        XCTAssertEqual(s?.counts, WireThreadCounts(turns: 2, pendingDiffs: 2, openQuestions: 1))
        XCTAssertEqual(s?.excerpt, "Monday is safer.")
        XCTAssertEqual(s?.anchor?.quote, "We ship on Friday.")
        XCTAssertEqual(s?.anchor?.block, blocks.blocks.first { $0.text.contains("Friday") }?.index)
    }

    /// The phone's thread screen says "reads files only" as the Mac's header does: true for an
    /// agent with no shell, absent for one that runs read commands — since wave 2 stream C, every
    /// agent (grok and opencode included) has a shell inside the agent sandbox.
    func testTheSummarySaysWhenTheAgentReadsFilesOnly() {
        for agent in AgentID.allCases {
            var r = record(ThreadID(), status: .open)
            r.agent = agent
            let s = IntakeThreadProjection.summary(r, reader: FakeThreadReader(records: [r]), blocks: PlanBlocks.split(markdown))
            XCTAssertEqual(s.readsFilesOnly, HeadlessCommand.threadReadsFilesOnly(agent) ? true : nil, "\(agent)")
        }
        XCTAssertFalse(AgentID.allCases.contains(where: HeadlessCommand.threadReadsFilesOnly))
    }

    func testWholePlanThreadHasNoAnchor() {
        let (reader, _, b) = fixture()
        let s = IntakeThreadProjection.threads(reader: reader, blocks: PlanBlocks.split(markdown)).first { $0.id == b.raw }
        XCTAssertNil(s?.anchor)
    }

    func testPendingDiffsListPendingAndStaleButNotDecided() {
        let (reader, a, _) = fixture()
        let blocks = PlanBlocks.split(markdown)
        let diffs = IntakeThreadProjection.pendingDiffs(reader: reader, blocks: blocks)
        XCTAssertEqual(Set(diffs.map(\.state)), ["pending", "stale"])
        XCTAssertTrue(diffs.allSatisfy { $0.thread == a.raw && $0.old == "We ship on Friday." })
        XCTAssertTrue(diffs.allSatisfy { $0.blockIndex == blocks.blocks.first { $0.text.contains("Friday") }?.index })
    }

    private func running(_ seq: Int, you: String) -> ThreadTurn {
        ThreadTurn(seq: seq, messageID: "m\(seq)", you: you, checkpoint: 3, startedAt: date)
    }

    private func activity(_ events: [ActivityEvent]) -> SeatActivity {
        var a = SeatActivity(agent: .codex, startedAt: date)
        a.recent = events
        return a
    }

    /// The step list rides the turn the agent is working on, not the messages queued behind it,
    /// and only while the thread answers.
    func testTheRunningTurnCarriesTheLiveStepsAndAQueuedOneDoesNot() throws {
        let t = ThreadID()
        let events = [ActivityEvent(kind: .read, object: "PLAN.md", at: date, verb: "Reading"),
                      ActivityEvent(kind: .search, object: "\"drawer\"", at: date, verb: "Searching")]
        let reader = FakeThreadReader(records: [record(t, status: .answering)],
                                      turnsByThread: [t: [turn(1, reply: "Done."), running(2, you: "more"), running(3, you: "and")]],
                                      live: [t: activity(events)])
        let page = try XCTUnwrap(IntakeThreadProjection.page(reader: reader, thread: t, since: nil, blocks: PlanBlocks.split(markdown)))
        XCTAssertNil(page.turns[0].steps)
        XCTAssertEqual(page.turns[1].steps, [WireThreadStep(label: "Read PLAN.md", done: true),
                                             WireThreadStep(label: "Searching for “drawer”", done: false)])
        XCTAssertNil(page.turns[2].steps, "queued behind the running turn: it has not started")

        var resting = reader
        resting.records = [record(t, status: .open)]
        let quiet = try XCTUnwrap(IntakeThreadProjection.page(reader: resting, thread: t, since: nil, blocks: PlanBlocks.split(markdown)))
        XCTAssertTrue(quiet.turns.allSatisfy { $0.steps == nil }, "no steps once the thread is not answering")
    }

    /// An agent that has done nothing yet, or a Mac with no activity file, sends no steps: the
    /// phone shows nothing below its pill rather than something made up.
    func testNoActivityMeansNoStepsField() throws {
        let t = ThreadID()
        let reader = FakeThreadReader(records: [record(t, status: .answering)], turnsByThread: [t: [running(1, you: "why?")]])
        let page = try XCTUnwrap(IntakeThreadProjection.page(reader: reader, thread: t, since: nil, blocks: PlanBlocks.split(markdown)))
        XCTAssertNil(page.turns[0].steps)
    }

    func testAStoppedTurnIsMarkedStoppedOnTheWire() throws {
        let t = ThreadID()
        var stopped = turn(1)
        stopped.stopped = true
        let reader = FakeThreadReader(records: [record(t, status: .open)], turnsByThread: [t: [stopped, turn(2, reply: "ok")]])
        let page = try XCTUnwrap(IntakeThreadProjection.page(reader: reader, thread: t, since: nil, blocks: PlanBlocks.split(markdown)))
        XCTAssertEqual(page.turns.map(\.stopped), [true, nil])
    }

    func testNeedingYouCountsOnlyNeedsYouThreads() {
        let (reader, _, _) = fixture()
        XCTAssertEqual(IntakeThreadProjection.needingYou(reader: reader), 1)
        XCTAssertEqual(IntakeThreadProjection.needingYou(reader: FakeThreadReader()), 0)
    }

    func testPageHonoursSinceAndLinksDiffsAndQuestionsToTheirTurn() {
        let (reader, a, _) = fixture()
        let blocks = PlanBlocks.split(markdown)
        let full = IntakeThreadProjection.page(reader: reader, thread: a, since: nil, blocks: blocks)
        XCTAssertEqual(full?.turns.map(\.seq), [1, 2])
        XCTAssertEqual(full?.turns[1].questions?.first?.id, "q1")
        XCTAssertEqual(full?.turns[1].diffs?.count, 3)
        let later = IntakeThreadProjection.page(reader: reader, thread: a, since: 1, blocks: blocks)
        XCTAssertEqual(later?.turns.map(\.seq), [2])
        XCTAssertNil(IntakeThreadProjection.page(reader: reader, thread: ThreadID(), since: nil, blocks: blocks))
    }

    func testAnswersRideTheirTurn() {
        let a = ThreadID()
        var t = turn(3)
        t.answers = [StructuredAnswer(questionID: "q1", selected: ["fri"])]
        let reader = FakeThreadReader(records: [record(a, status: .answering)], turnsByThread: [a: [t]])
        let page = IntakeThreadProjection.page(reader: reader, thread: a, since: nil, blocks: PlanBlocks.split(markdown))
        XCTAssertEqual(page?.turns.first?.answers, [WireStructuredAnswer(questionID: "q1", selected: ["fri"])])
    }
}
