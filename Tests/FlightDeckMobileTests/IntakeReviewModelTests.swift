import FleetKit
import XCTest
@testable import FlightDeckMobile

/// Serves queued reviews, one per ask, answered on demand: a read in flight can be held while
/// another is asked for.
@MainActor
private final class ReviewStub: IntakeFetching, ReviewFetching {
    private(set) var asked = 0
    private var held: [(Result<WireReleaseReview, FleetRequestError>) -> Void] = []

    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        then(.failure(.disconnected))
    }
    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {}
    func intakeReview(_ id: UUID, then: @escaping (Result<WireReleaseReview, FleetRequestError>) -> Void) {
        asked += 1
        held.append(then)
    }
    func answer(_ result: Result<WireReleaseReview, FleetRequestError>) { held.removeFirst()(result) }
}

@MainActor
private final class Commander: IntakeCommanding {
    private(set) var commands: [FleetCommand] = []
    private var pending: [(Result<Void, FleetRequestError>) -> Void] = []
    func sendIntake(_ command: FleetCommand, then: @escaping (Result<Void, FleetRequestError>) -> Void) {
        commands.append(command)
        pending.append(then)
    }
    func answer(_ result: Result<Void, FleetRequestError>) { pending.removeFirst()(result) }
}

@MainActor
final class IntakeReviewModelTests: XCTestCase {
    private let intake = UUID()

    // MARK: fixtures

    private static func task(_ op: Int, _ title: String, drift: WireTaskDrift? = nil, dropped: Bool = false,
                             also: Int = 0, revised: Bool = false, edited: Bool = false, waits: Bool = false) -> WireReviewTask {
        WireReviewTask(op: op, id: "new:t\(op)", title: title, origin: "new", type: "task", priority: 2,
                       isDropped: dropped, undoOp: dropped ? op : nil, alsoDrops: also, drift: drift,
                       revised: revised, reviewEdited: edited, waitsForRelease: waits)
    }

    private static func review(_ tasks: [WireReviewTask], canRelease: Bool = true, help: String? = nil,
                               state: String = "review") -> WireReleaseReview {
        WireReleaseReview(state: state, summary: "3 new tasks", canRelease: canRelease, releaseHelp: help,
                          releaseButton: "Release 3 New Tasks", confirmation: "Writes 3 new tasks.", tasks: tasks)
    }

    private func detail(state: String = "review", etag: String = "e1", flag: Bool? = true) -> WireIntakeDetail {
        var d = WireIntakeDetail(
            etag: etag, project: UUID(),
            summary: WireIntakeSummary(id: intake, title: "T", state: state, needsAttention: true, createdAt: Date(timeIntervalSince1970: 0)),
            intent: "i", servedAt: Date(timeIntervalSince1970: 0))
        d.review = flag
        return d
    }

    // MARK: layout

    func testRowsSortIntoDecisionsImpossibleAndTasks() {
        let drifted = Self.task(1, "Drifted", drift: WireTaskDrift(kind: "drifted", reason: "r"))
        let confirmed = Self.task(2, "Confirmed", drift: WireTaskDrift(kind: "drifted", reason: "r", confirmed: true))
        let gone = Self.task(3, "Gone", drift: WireTaskDrift(kind: "impossible", reason: "fd-1 no longer exists"))
        let droppedDrifted = Self.task(4, "Dropped", drift: WireTaskDrift(kind: "drifted", reason: "r"), dropped: true)
        let plain = Self.task(5, "Plain")
        let layout = ReviewLayout(Self.review([drifted, confirmed, gone, droppedDrifted, plain]))
        XCTAssertEqual(layout.needsDecision.map(\.op), [1])
        XCTAssertEqual(layout.cannotWrite.map(\.op), [3])
        XCTAssertEqual(layout.tasks.map(\.op), [2, 4, 5], "a dropped row stays in the list, where Undo is")
    }

    func testRowWordsComeFromTheMacsFields() {
        let t = Self.task(1, "T", also: 2, revised: true, edited: true, waits: true)
        XCTAssertEqual(ReviewLayout.facts(t), "task · P2")
        XCTAssertEqual(ReviewLayout.badges(t), ["Revised", "Edited on Mac", "Waits for release"])
        XCTAssertEqual(ReviewLayout.alsoDrops(t), "Also drops 2 linked items")
        XCTAssertEqual(ReviewLayout.alsoDrops(Self.task(1, "T", also: 1)), "Also drops 1 linked item")
        XCTAssertNil(ReviewLayout.alsoDrops(Self.task(1, "T")))
        XCTAssertEqual(ReviewLayout.badges(Self.task(2, "Plain")), [])
    }

    func testTheReleaseButtonSaysWhyItIsBlockedAndNotWhileFree() {
        let blocked = Self.review([], canRelease: false, help: "Release is blocked: 1 task changed since triage. Confirm or drop it first.")
        let off = ReleaseButtonModel.make(blocked, inFlight: [], live: true)
        XCTAssertFalse(off.enabled)
        XCTAssertEqual(off.help, blocked.releaseHelp)
        XCTAssertEqual(off.title, "Release 3 New Tasks")

        let free = ReleaseButtonModel.make(Self.review([]), inFlight: [], live: true)
        XCTAssertTrue(free.enabled)
        XCTAssertNil(free.help)

        XCTAssertFalse(ReleaseButtonModel.make(Self.review([]), inFlight: [], live: false).enabled, "link lost")
        let busy = ReleaseButtonModel.make(Self.review([]), inFlight: [.release], live: true)
        XCTAssertEqual(busy.title, "Releasing…")
        XCTAssertFalse(busy.enabled)
    }

    func testSendBackNeedsANoteAndATaskAndSendsOnlyKeptOnes() {
        let review = Self.review([Self.task(1, "A"), Self.task(2, "B", dropped: true), Self.task(3, "C")])
        var draft = SendBackDraft()
        XCTAssertFalse(draft.canSend)
        draft.note = "  \n "
        draft.chosen = ["new:t1"]
        XCTAssertFalse(draft.canSend, "a blank note is no note")
        draft.note = "Split A"
        draft.chosen = []
        XCTAssertFalse(draft.canSend)
        draft.chosen = ["new:t3", "new:t2", "new:t1", "new:gone"]
        XCTAssertTrue(draft.canSend)
        XCTAssertEqual(draft.chosenIDs(in: review), ["new:t1", "new:t3"], "dropped and vanished tasks are not sent")
    }

    func testReleasedWordsReadTheResult() {
        XCTAssertEqual(IntakeReviewSections.releasedLine(WireReleaseResult(taskCount: 3), partial: false), "Released 3 tasks.")
        XCTAssertEqual(IntakeReviewSections.releasedLine(WireReleaseResult(taskCount: 1), partial: false), "Released 1 task.")
        XCTAssertEqual(IntakeReviewSections.releasedLine(WireReleaseResult(taskCount: 2, error: "br failed"), partial: true),
                       "Released 2 tasks, then stopped.")
        XCTAssertEqual(IntakeReviewSections.releasedLine(nil, partial: false), "Released.")
    }

    // MARK: reading

    func testItReadsOnlyFromAMacThatLicensesItAndOnlyWhenTheDetailMoved() {
        let stub = ReviewStub()
        let model = IntakeReviewModel(id: intake, fetcher: stub)
        model.observe(detail(flag: nil))
        model.observe(detail(state: "shaping"))
        XCTAssertEqual(stub.asked, 0, "no flag and not a review state: nothing asked")

        model.observe(detail())
        XCTAssertEqual(stub.asked, 1)
        stub.answer(.success(Self.review([Self.task(1, "A")])))
        XCTAssertEqual(model.review?.tasks.map(\.title), ["A"])

        model.observe(detail())
        XCTAssertEqual(stub.asked, 1, "the same etag is not a reason to read")
        model.observe(detail(etag: "e2"))
        XCTAssertEqual(stub.asked, 2, "a changed etag — a drop made on the Mac too — is")
        stub.answer(.success(Self.review([])))
        model.observe(detail(state: "releasing", etag: "e2"))
        XCTAssertEqual(stub.asked, 3, "release starting is a reason")
    }

    func testAReadAskedForDuringAReadIsRunAfterItNotInsteadOfIt() {
        let stub = ReviewStub()
        let model = IntakeReviewModel(id: intake, fetcher: stub)
        model.refresh()
        model.refresh()
        XCTAssertEqual(stub.asked, 1, "one in flight")
        stub.answer(.success(Self.review([Self.task(1, "before the drop")])))
        XCTAssertEqual(stub.asked, 2, "the later ask follows, so an older answer never stands over a newer edit")
        stub.answer(.success(Self.review([Self.task(1, "after the drop")])))
        XCTAssertEqual(model.review?.tasks.first?.title, "after the drop")
    }

    func testFailuresKeepWhatIsShownExceptMovedOnAndSayWhyInWords() {
        let stub = ReviewStub()
        let model = IntakeReviewModel(id: intake, fetcher: stub)
        model.load(Self.review([Self.task(1, "A")]))
        model.refresh()
        stub.answer(.failure(.disconnected))
        XCTAssertNotNil(model.review, "a lost link keeps the last read")
        XCTAssertNil(model.failure)

        model.refresh()
        stub.answer(.failure(.server(code: "review_unavailable")))
        XCTAssertNotNil(model.review)
        XCTAssertEqual(model.failure, "Your Mac couldn't check the task graph for changes. Try again.")

        model.refresh()
        stub.answer(.failure(.server(code: "intake_moved_on")))
        XCTAssertNil(model.review, "no longer in review: the detail says what it is now")
        XCTAssertNil(model.failure)
    }

    // MARK: commands

    func testEachCommandIsTheMacsOwnWireOpAndReadsAgainOnAck() {
        let commander = Commander()
        let commands = IntakeCommandModel(intake: intake, commander: commander)
        var acks = 0
        commands.reviewOp(4, "drop") { acks += 1 }
        commands.reviewOp(4, "confirm") { acks += 1 }
        commands.release { acks += 1 }
        commands.sendBack(note: "Split it", chosen: ["new:t1"]) { acks += 1 }
        guard commander.commands.count == 4,
              case .intakeReviewOp(let id, _, 4, "drop") = commander.commands[0],
              case .intakeReviewOp(_, _, 4, "confirm") = commander.commands[1],
              case .intakeRelease = commander.commands[2],
              case .intakeSendBack(_, _, "Split it", ["new:t1"]) = commander.commands[3]
        else { return XCTFail("\(commander.commands)") }
        XCTAssertEqual(id, intake)
        XCTAssertEqual(commands.inFlight, [.reviewOp(4, "drop"), .reviewOp(4, "confirm"), .release,
                                           .sendBack(note: "Split it", chosen: ["new:t1"])])
        for _ in 0..<4 { commander.answer(.success(())) }
        XCTAssertEqual(acks, 4)
        XCTAssertTrue(commands.inFlight.isEmpty)
    }

    func testARefusalIsShownInTheMacsWordsAndKeepsNothingInFlight() {
        let commander = Commander()
        let commands = IntakeCommandModel(intake: intake, commander: commander)
        commands.sendBack(note: "x", chosen: ["new:t1"]) {}
        commander.answer(.failure(.server(code: RoundsRefusal.prefix + "A single task has no planning rounds to send it back to.")))
        XCTAssertEqual(commands.message, "A single task has no planning rounds to send it back to.")
        XCTAssertTrue(commands.inFlight.isEmpty)

        commands.release {}
        commander.answer(.failure(.server(code: "release_blocked")))
        XCTAssertEqual(commands.message, "Release is blocked right now. Check the review and try again.")
        commands.reviewOp(1, "drop") {}
        commander.answer(.failure(.server(code: "unknown_op")))
        XCTAssertEqual(commands.message, "That task is no longer in this plan.")
        commands.reviewOp(1, "restore") {}
        commander.answer(.failure(.server(code: "intake_moved_on")))
        XCTAssertEqual(commands.message, "This intake has moved on.")
    }

    /// A token kept after a reply timed out is for that block: the same answers to a new block on
    /// the task are a new press, or the Mac would ack them as the old one and type nothing.
    func testTheSameAnswersToANewBlockAreANewPress() async {
        let commander = Commander()
        let commands = IntakeCommandModel(intake: intake, commander: commander, timeout: .milliseconds(20))
        let old = WireTaskBlocker(key: "k1", agentName: "A", summary: "s"), new = WireTaskBlocker(key: "k2", agentName: "A", summary: "s")
        commands.blockerReply(task: "new:t1", blocker: old, answers: [:], note: "Go ahead") {}
        try? await Task.sleep(for: .milliseconds(80))
        commands.blockerReply(task: "new:t1", blocker: new, answers: [:], note: "Go ahead") {}
        commands.blockerReply(task: "new:t1", blocker: old, answers: [:], note: "Go ahead") {}
        guard commander.commands.count == 3, case .intakeBlockerReply(_, let first, _, "k1", _, _) = commander.commands[0],
              case .intakeBlockerReply(_, let second, _, "k2", _, _) = commander.commands[1],
              case .intakeBlockerReply(_, let retry, _, "k1", _, _) = commander.commands[2] else { return XCTFail("\(commander.commands)") }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first, retry, "a repeat to the same block carries its kept token")
    }

    func testAnUndoIsANewPressNotTheKeptTokenOfADropThatTimedOut() async {
        let commander = Commander()
        let commands = IntakeCommandModel(intake: intake, commander: commander, timeout: .milliseconds(20))
        commands.reviewOp(1, "drop") {}
        try? await Task.sleep(for: .milliseconds(80))
        commands.reviewOp(1, "restore") {}
        commands.reviewOp(1, "drop") {}
        guard case .intakeReviewOp(_, let first, _, "drop") = commander.commands[0],
              case .intakeReviewOp(_, let undo, _, "restore") = commander.commands[1],
              case .intakeReviewOp(_, let retry, _, "drop") = commander.commands[2] else { return XCTFail() }
        XCTAssertNotEqual(first, undo)
        XCTAssertEqual(first, retry, "a repeat of the timed-out press carries its token, which the Mac dedupes")
    }

    // MARK: released, live

    private static let fields = [
        WireBlockerField(id: "retention", label: "Audit log retention", kind: "choice", options: ["1 year", "7 years"]),
        WireBlockerField(id: "stores", label: "Stores", kind: "multi", options: ["S3", "SQLite", "Postgres"]),
        WireBlockerField(id: "keySet", label: "I set the key", kind: "check"),
        WireBlockerField(id: "region", label: "Region", kind: "text"),
        WireBlockerField(id: "notes", label: "Notes", kind: "longText"),
    ]
    private static func blocker(_ key: String = "k1", fields: [WireBlockerField]? = fields) -> WireTaskBlocker {
        WireTaskBlocker(key: key, agentName: "PinkPelican", summary: "Need the audit retention period",
                        since: Date(timeIntervalSince1970: 1_800_000_000), fields: fields)
    }
    private static func live(_ op: Int, status: String, holder: String? = nil, blocker: WireTaskBlocker? = nil,
                             dropped: Bool = false) -> WireReviewTask {
        var t = task(op, "T\(op)", dropped: dropped)
        t.status = status; t.holder = holder; t.blocker = blocker
        return t
    }

    /// Released, the plan's tasks are the swarm's: the same rows, and nothing on them sends.
    func testAReleasedReviewOffersNoDropUndoOrSendBack() {
        var released = Self.review([Self.live(1, status: "inProgress"), Self.live(2, status: "ready", dropped: true)],
                                   canRelease: false, state: "released")
        released.canSendBack = true
        XCTAssertFalse(ReviewLayout.isEditable(released))
        XCTAssertEqual(ReviewLayout.actions(released.tasks[0], in: released), [])
        XCTAssertEqual(ReviewLayout.actions(released.tasks[1], in: released), [], "a dropped ghost has no Undo either")
        released.state = "partiallyReleased"
        XCTAssertEqual(ReviewLayout.actions(released.tasks[0], in: released), [])
        XCTAssertEqual(ReviewLayout(released).tasks.map(\.op), [1, 2], "every row still shows")

        var inReview = Self.review([Self.task(1, "A"), Self.task(2, "B", dropped: true)])
        inReview.canSendBack = false
        XCTAssertTrue(ReviewLayout.isEditable(inReview))
        XCTAssertEqual(ReviewLayout.actions(inReview.tasks[0], in: inReview), [.drop])
        XCTAssertEqual(ReviewLayout.actions(inReview.tasks[1], in: inReview), [.undo])
        inReview.canSendBack = true
        XCTAssertEqual(ReviewLayout.actions(inReview.tasks[0], in: inReview), [.drop, .sendBack])
    }

    /// The Mac's statuses and colours, with an agent waiting on you drawn as Blocked in red.
    func testStatusesDrawAsTheMacsAndABlockedAgentReadsBlockedInRed() {
        XCTAssertEqual(TaskStatusStyle.make(Self.live(1, status: "inProgress", blocker: Self.blocker())),
                       TaskStatusStyle(word: "Blocked", tint: .red))
        XCTAssertEqual(TaskStatusStyle.make(status: "ready"), TaskStatusStyle(word: "ready", tint: .green))
        XCTAssertEqual(TaskStatusStyle.make(status: "blocked"), TaskStatusStyle(word: "blocked", tint: .orange))
        XCTAssertEqual(TaskStatusStyle.make(status: "inProgress"), TaskStatusStyle(word: "in progress", tint: .blue))
        XCTAssertEqual(TaskStatusStyle.make(status: "done"), TaskStatusStyle(word: "done", tint: .gray))
        XCTAssertEqual(TaskStatusStyle.make(status: "deferred"), TaskStatusStyle(word: "deferred", tint: .secondary))
        XCTAssertEqual(TaskStatusStyle.make(status: "notReleased"), TaskStatusStyle(word: "not released", tint: .secondary))
        XCTAssertNil(TaskStatusStyle.make(status: nil))

        let held = Self.live(1, status: "inProgress", holder: "PinkPelican")
        XCTAssertEqual(ReviewLayout.facts(held), "task · P2 · held by PinkPelican")
        let review = Self.review([held, Self.live(2, status: "ready", blocker: Self.blocker()),
                                  Self.live(3, status: "inProgress", blocker: Self.blocker("k3"))], state: "released")
        XCTAssertEqual(ReviewLayout.blockedLine(review), "2 tasks blocked, waiting on you: PinkPelican on “T2” and 1 more")
        XCTAssertEqual(ReviewLayout.blockedLine(Self.review([held], state: "released")), nil)
        XCTAssertEqual(ReviewLayout.blockedLine(Self.review([review.tasks[1]], state: "released")), "PinkPelican is waiting on you: “T2”")
        XCTAssertEqual(BlockedTaskSection.byline(Self.blocker(fields: nil), now: Date(timeIntervalSince1970: 1_800_000_000 + 2 * 86_400)),
                       "PinkPelican · 2 days ago")
        XCTAssertEqual(BlockedTaskSection.noteTitle([]), "Reply")
        XCTAssertEqual(BlockedTaskSection.noteTitle(Self.fields), "Anything else")
    }

    /// Each kind of answer as the wire carries it; the Mac maps it back by the field's kind.
    func testAnswersGoOnTheWireByFieldKind() {
        let f = Self.fields
        var draft = BlockerDraft(key: "k1")
        XCTAssertFalse(draft.canSend(f))
        draft.choose("7 years", in: f[0])
        draft.pick("Postgres", true, in: f[1])
        draft.pick("S3", true, in: f[1])
        draft.pick("SQLite", true, in: f[1])
        draft.pick("SQLite", false, in: f[1])
        draft.check(true, f[2])
        draft.setText("eu-west-1", f[3])
        draft.setText("   ", f[4])
        XCTAssertEqual(draft.wire(f), ["retention": ["7 years"], "stores": ["S3", "Postgres"], "keySet": ["true"],
                                       "region": ["eu-west-1"]], "options in the form's order; a blank text is no answer")
        XCTAssertTrue(draft.canSend(f))

        draft.check(false, f[2])
        XCTAssertNil(draft.wire(f)["keySet"], "an unticked box is no answer")
        draft.choose(nil, in: f[0])
        XCTAssertNil(draft.wire(f)["retention"])

        var words = BlockerDraft(key: "k2")
        XCTAssertFalse(words.canSend([]))
        words.note = "  "
        XCTAssertFalse(words.canSend([]), "a blank note is no reply")
        words.note = "Use the EU bucket."
        XCTAssertTrue(words.canSend([]))
    }

    /// The 1.5 s refresh replaces the read, never the answers being written; a new block on the
    /// task starts afresh, and a sent reply clears them.
    func testABlockerDraftSurvivesARefreshAndClearsWhenSent() {
        let stub = ReviewStub()
        let model = IntakeReviewModel(id: intake, fetcher: stub)
        let blocked = Self.live(1, status: "inProgress", blocker: Self.blocker())
        model.load(Self.review([blocked], state: "released"))
        var draft = model.blockerDraft(blocked.id, for: Self.blocker())
        draft.choose("1 year", in: Self.fields[0])
        draft.note = "half typed"
        model.setBlockerDraft(draft, for: blocked.id)

        model.refresh()
        stub.answer(.success(Self.review([Self.live(1, status: "inProgress", holder: "PinkPelican", blocker: Self.blocker())],
                                         state: "released")))
        XCTAssertEqual(model.task(blocked.id)?.holder, "PinkPelican", "the read moved")
        XCTAssertEqual(model.blockerDraft(blocked.id, for: Self.blocker()), draft, "the answers did not")

        XCTAssertEqual(model.blockerDraft(blocked.id, for: Self.blocker("k2")), BlockerDraft(key: "k2"),
                       "answers to a block that was replaced are not offered for the new one")

        let commander = Commander()
        let commands = IntakeCommandModel(intake: intake, commander: commander)
        commands.blockerReply(task: blocked.id, blocker: Self.blocker(), answers: draft.wire(Self.fields), note: draft.note) {
            model.clearBlockerDraft(blocked.id)
        }
        guard case .intakeBlockerReply(let id, _, "new:t1", "k1", let answers, "half typed") = commander.commands.first
        else { return XCTFail("\(commander.commands)") }
        XCTAssertEqual(id, intake)
        XCTAssertEqual(answers, ["retention": ["1 year"]])
        commander.answer(.success(()))
        XCTAssertEqual(model.blockerDraft(blocked.id, for: Self.blocker()), BlockerDraft(key: "k1"), "sent: cleared")

        commands.blockerReply(task: blocked.id, blocker: Self.blocker(), answers: [:], note: "x") {}
        commander.answer(.failure(.server(code: "not_blocked")))
        XCTAssertEqual(commands.message, "This task isn't waiting on that any more.")
        commands.blockerReply(task: blocked.id, blocker: Self.blocker(), answers: [:], note: "x") {}
        commander.answer(.failure(.server(code: RoundsRefusal.prefix + "The agent's tab is closed.")))
        XCTAssertEqual(commands.message, "The agent's tab is closed.", "the Mac's words")
    }
}
