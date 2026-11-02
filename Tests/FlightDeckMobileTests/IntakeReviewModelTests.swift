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
}
