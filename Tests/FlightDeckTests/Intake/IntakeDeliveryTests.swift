import XCTest
import IntakeKit
@testable import FlightDeck

/// Records every argv it's called with and answers by matching "<exe> <first arg>" against
/// `responses`, defaulting to a clean success — enough to drive `IntakeDelivery` through a
/// realistic `br update` / `br comments add` sequence without a real process.
private final class FakeRunner: FlywheelProcessRunner, @unchecked Sendable {
    struct Broken: Error {}
    private(set) var argv: [[String]] = []
    var responses: [String: (stdout: String, exitCode: Int32)] = [:]
    var stderr: [String: String] = [:]
    var throwing = false
    /// `br show`: every task is in progress under BlueFalcon unless a test says otherwise.
    var status = "in_progress", assignee = "BlueFalcon"
    /// Runs after a reclaim's `br update`, as another agent might.
    var afterUpdate: (FakeRunner) -> Void = { _ in }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let (stdout, _, code) = try await runCapturingStderr(exe, args, cwd: cwd)
        return (stdout, code)
    }
    func runCapturingStderr(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        argv.append([exe] + args)
        if throwing { throw Broken() }
        let key = ([exe] + args.prefix(1)).joined(separator: " ")
        if let (stdout, code) = responses[key] { return (stdout, stderr[key] ?? "", code) }
        if key == "br show" { return (#"[{"id":"\#(args[1])","status":"\#(status)","assignee":"\#(assignee)"}]"#, "", 0) }
        if key == "br update" { status = "open"; assignee = ""; afterUpdate(self) }
        return ("", "", 0)
    }
    var updates: [[String]] { argv.filter { $0.prefix(2) == ["br", "update"] } }
    /// The text of every comment written, in order.
    var comments: [String] {
        argv.filter { $0.prefix(3) == ["br", "comments", "add"] }.map { $0[4] }
    }
}

@MainActor
final class IntakeDeliveryTests: XCTestCase {
    private let prefix = "[Flight Deck notice, not user consent] "
    private let intakeID = UUID()

    private func makeDelivery(
        runner: FakeRunner,
        inject: @escaping (String, String, UUID) async -> Bool = { _, _, _ in true },
        notice: @escaping (String, String) async -> Bool = { _, _ in true },
        releaseLocks: @escaping (String) -> Void = { _ in }
    ) -> IntakeDelivery {
        IntakeDelivery(runner: runner, brPath: "br", inject: inject, notice: notice, releaseLocks: releaseLocks)
    }

    private func deliver(_ delivery: IntakeDelivery, _ actions: [DeliveryAction]) async -> [String] {
        let reclaims = await delivery.reclaim(actions, project: "/tmp/proj", intakeID: intakeID)
        let warnings = await delivery.tell(actions, after: reclaims, project: "/tmp/proj", intakeID: intakeID)
        return reclaims.warnings + warnings
    }

    private static func planned(_ rating: DeliveryRating, live: Bool) -> [DeliveryAction] {
        let edit = ChangeSet(graphObservedAt: .distantPast, ops: [
            .editBead(id: "b1", set: FieldSet(title: "x"), pre: Precondition(status: "in_progress", assignee: "BlueFalcon"),
                      delivery: Delivery(rating: rating, reason: "why"))])
        return DeliveryPlanner.plan(edit, ratings: [:], hasSession: { _ in live })
    }

    private static let stop = "Stop work on b1: why. It has been reclaimed and returned to open."

    // MARK: - Notices and comments

    func testANoticeGoesToItsAgentAndWritesNothing() async {
        let runner = FakeRunner()
        var seen: [(String, String)] = []
        let delivery = makeDelivery(runner: runner, notice: { seen.append(($0, $1)); return true })

        let warnings = await deliver(delivery, [.notice(agent: "BlueFalcon", bead: "b1", text: prefix + "hello")])

        XCTAssertEqual(warnings, [])
        XCTAssertEqual(seen.map(\.0), ["BlueFalcon"])
        XCTAssertEqual(seen.map(\.1), [prefix + "hello"])
        XCTAssertEqual(runner.argv, [])
    }

    func testACommentIsWrittenOnTheTask() async {
        let runner = FakeRunner()
        let warnings = await deliver(makeDelivery(runner: runner),
                                     [.comment(agent: "BlueFalcon", bead: "b1", text: prefix + "For BlueFalcon: hello")])

        XCTAssertEqual(warnings, [])
        XCTAssertEqual(runner.argv, [["br", "comments", "add", "b1", prefix + "For BlueFalcon: hello",
                                      "--actor", "flightdeck-intake:\(intakeID.uuidString)"]])
    }

    func testAFailedNoticeBecomesAComment() async {
        let runner = FakeRunner()
        let warnings = await deliver(makeDelivery(runner: runner, notice: { _, _ in false }),
                                     [.notice(agent: "BlueFalcon", bead: "b1", text: prefix + "hello")])

        XCTAssertEqual(warnings, [], "the comment reached the task, so there is nothing to warn about")
        XCTAssertEqual(runner.comments, [prefix + "For BlueFalcon: hello"])
    }

    func testAFailedInjectBecomesAComment() async {
        let runner = FakeRunner()
        let warnings = await deliver(makeDelivery(runner: runner, inject: { _, _, _ in false }),
                                     [.inject(agent: "BlueFalcon", bead: "b1", text: "hello")])

        XCTAssertEqual(warnings, [])
        XCTAssertEqual(runner.comments, [prefix + "For BlueFalcon: hello"])
    }

    /// The last resort: a comment that could not be written is the maintainer's to pass on.
    func testAFailedCommentIsAWarningThatNamesTheHolderAndTheTask() async {
        for actions: [DeliveryAction] in [[.notice(agent: "BlueFalcon", bead: "b1", text: prefix + "hello")],
                                          [.inject(agent: "BlueFalcon", bead: "b1", text: "hello")],
                                          [.comment(agent: "BlueFalcon", bead: "b1", text: prefix + "hello")]] {
            let runner = FakeRunner()
            runner.responses["br comments"] = ("database is locked\nsecond line", 1)
            let delivery = makeDelivery(runner: runner, inject: { _, _, _ in false }, notice: { _, _ in false })

            let warnings = await deliver(delivery, actions)

            XCTAssertEqual(warnings.count, 1, "\(actions)")
            let warning = warnings.first ?? ""
            for part in ["BlueFalcon", "b1", "database is locked"] { XCTAssertTrue(warning.contains(part), warning) }
            XCTAssertFalse(warning.contains("second line"), warning)
        }
    }

    func testABrThatCannotRunIsAWarningToo() async {
        let runner = FakeRunner()
        runner.throwing = true
        let warnings = await deliver(makeDelivery(runner: runner, notice: { _, _ in false }),
                                     [.notice(agent: "BlueFalcon", bead: "b1", text: prefix + "hello")])
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings.first?.contains("BlueFalcon") == true, "\(warnings)")
    }

    /// One holder's failure must not cost the next one its notice.
    func testAFailureDoesNotStopTheRest() async {
        let runner = FakeRunner()
        runner.responses["br comments"] = ("locked", 1)
        var told: [String] = []
        let delivery = makeDelivery(runner: runner, notice: { agent, _ in told.append(agent); return agent != "BlueFalcon" })

        let warnings = await deliver(delivery, [.notice(agent: "BlueFalcon", bead: "b1", text: "x"),
                                                .notice(agent: "RedFox", bead: "b2", text: "x")])

        XCTAssertEqual(told, ["BlueFalcon", "RedFox"])
        XCTAssertEqual(warnings.count, 1)
    }

    /// Whatever the edit and whatever breaks, the holder hears of it, or the maintainer does.
    func testNoHolderIsSilentlyMissed() async {
        for rating in DeliveryRating.allCases {
            for live in [true, false] {
                let runner = FakeRunner()
                let delivery = makeDelivery(runner: runner, inject: { _, _, _ in false }, notice: { _, _ in false })
                _ = await deliver(delivery, Self.planned(rating, live: live))
                XCTAssertEqual(runner.comments.count, 1, "\(rating), live: \(live)")

                let broken = FakeRunner()
                broken.responses["br comments"] = ("locked", 1)
                let warnings = await deliver(makeDelivery(runner: broken, inject: { _, _, _ in false }, notice: { _, _ in false }),
                                             Self.planned(rating, live: live))
                XCTAssertEqual(warnings.count, 1, "\(rating), live: \(live)")
            }
        }
    }

    func testDeliveryRunsOnlyBr() async {
        for reach in [true, false] {
            let runner = FakeRunner()
            let delivery = makeDelivery(runner: runner, inject: { _, _, _ in reach }, notice: { _, _ in reach })
            for rating in DeliveryRating.allCases {
                for live in [true, false] { _ = await deliver(delivery, Self.planned(rating, live: live)) }
            }
            XCTAssertFalse(runner.argv.isEmpty)
            XCTAssertEqual(Set(runner.argv.map { $0[0] }), ["br"])
        }
    }

    func testNoActionsRunNothing() async {
        let runner = FakeRunner()
        let warnings = await deliver(makeDelivery(runner: runner), [])
        XCTAssertEqual(warnings, [])
        XCTAssertTrue(runner.argv.isEmpty)
    }

    // MARK: - Reclaim

    func testAReclaimFreesItsLocks() async {
        let runner = FakeRunner()
        var freed: [String] = []
        let delivery = makeDelivery(runner: runner, releaseLocks: { freed.append($0) })

        let warnings = await deliver(delivery, [.reclaim(bead: "b1", agent: "BlueFalcon", reason: "why")])

        XCTAssertEqual(warnings, [])
        XCTAssertEqual(freed, ["b1"])
        XCTAssertEqual(runner.argv, [["br", "show", "b1", "--json"],
                                     ["br", "update", "b1", "--status", "open", "--assignee", "",
                                      "--actor", "flightdeck-intake:\(intakeID.uuidString)"]])
    }

    /// Two edits that each invalidate one task take it back once; after that it is anyone's.
    func testTwoInvalidatingEditsToOneTaskReclaimItOnce() async {
        let runner = FakeRunner()
        // Another agent claims it the moment it is open.
        runner.afterUpdate = { $0.status = "in_progress"; $0.assignee = "BlueFalcon" }
        var freed: [String] = [], told: [String] = []
        let delivery = makeDelivery(runner: runner, inject: { told.append($1); _ = ($0, $2); return true },
                                    releaseLocks: { freed.append($0) })

        let warnings = await deliver(delivery, Self.planned(.invalidating, live: true) + Self.planned(.invalidating, live: true))

        XCTAssertEqual(warnings, [])
        XCTAssertEqual(runner.updates.count, 1)
        XCTAssertEqual(freed, ["b1"])
        XCTAssertEqual(told, [Self.stop, Self.stop])
    }

    /// No message waits between one reclaim and the next.
    func testEveryReclaimRunsBeforeAnyMessage() async {
        let runner = FakeRunner()
        var order: [String] = []
        runner.afterUpdate = { $0.status = "in_progress"; $0.assignee = "RedFox"; order.append("reclaim") }
        let delivery = makeDelivery(runner: runner, inject: { agent, _, _ in order.append(agent); return true })

        _ = await deliver(delivery, [.reclaim(bead: "b1", agent: "BlueFalcon", reason: "why"),
                                     .inject(agent: "BlueFalcon", bead: "b1", text: "stop"),
                                     .reclaim(bead: "b2", agent: "RedFox", reason: "why"),
                                     .inject(agent: "RedFox", bead: "b2", text: "stop")])

        XCTAssertEqual(order.prefix(2), ["reclaim", "reclaim"])
        XCTAssertEqual(Set(order.suffix(2)), ["BlueFalcon", "RedFox"])
    }

    /// Between plan and delivery a holder can finish the task, or lose it to another agent.
    func testATaskThatMovedOnIsLeftAloneAndItsHolderToldTheTruth() async throws {
        for (status, assignee, says) in [("closed", "BlueFalcon", "now closed"), ("in_progress", "RedFox", "now held by RedFox"),
                                         ("open", "", "now open")] {
            for reach in [true, false] {
                let runner = FakeRunner()
                runner.status = status; runner.assignee = assignee
                var freed: [String] = [], prompts: [String] = []
                let delivery = makeDelivery(runner: runner, inject: { _, text, _ in prompts.append(text); return reach },
                                            releaseLocks: { freed.append($0) })

                let warnings = await deliver(delivery, Self.planned(.invalidating, live: true))

                XCTAssertEqual(runner.updates, [], status)
                XCTAssertEqual(freed, [], status)
                XCTAssertEqual(prompts.count, 1, status)
                XCTAssertEqual(runner.comments.count, reach ? 0 : 1, status)
                for text in prompts + runner.comments {
                    XCTAssertTrue(text.contains("Stop work on b1: why."), text)
                    XCTAssertTrue(text.contains(says), text)
                    XCTAssertFalse(text.contains("has been reclaimed"), text)
                    XCTAssertFalse(text.contains("br update"), "it is not this holder's to reopen: \(text)")
                }
                XCTAssertEqual(warnings.count, 1, "the maintainer was promised it would be taken back")
                XCTAssertTrue(warnings.first?.contains(says) == true, "\(warnings)")
            }
        }
    }

    func testAnUnreadableTaskIsNotReclaimed() async {
        for reply: (String, Int32) in [("", 1), ("not json", 0), ("[]", 0), (#"[{"id":"b1"}]"#, 0)] {
            let runner = FakeRunner()
            runner.responses["br show"] = reply
            var freed: [String] = [], prompts: [String] = []
            let delivery = makeDelivery(runner: runner, inject: { _, text, _ in prompts.append(text); return true },
                                        releaseLocks: { freed.append($0) })

            let warnings = await deliver(delivery, Self.planned(.invalidating, live: true))

            XCTAssertEqual(runner.updates, [], reply.0)
            XCTAssertEqual(freed, [], reply.0)
            XCTAssertEqual(warnings.count, 1, reply.0)
            XCTAssertTrue(prompts.first?.contains("could not reclaim") == true, "\(prompts)")
        }
    }

    /// Only the stop-work text stands or falls with the reclaim.
    func testAnotherMessageAboutATaskNotReclaimedKeepsItsOwnWords() async {
        let runner = FakeRunner()
        runner.status = "closed"
        var prompts: [String] = []
        let delivery = makeDelivery(runner: runner, inject: { _, text, _ in prompts.append(text); return true })

        _ = await deliver(delivery, Self.planned(.invalidating, live: true) + [.inject(agent: "BlueFalcon", bead: "b1", text: "adjust")])

        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts.last, "adjust")
    }

    // MARK: - Many holders

    private static func notices(_ count: Int) -> [DeliveryAction] {
        (0..<count).map { .notice(agent: "Agent\($0)", bead: "b\($0)", text: "x") }
    }

    /// One blocked tab costs the others nothing, and no more than eight wait at once.
    func testHoldersAreToldEightAtATime() async {
        var waiting = 0, most = 0, told = 0
        let delivery = makeDelivery(runner: FakeRunner(), notice: { _, _ in
            waiting += 1; most = max(most, waiting)
            try? await Task.sleep(for: .milliseconds(30))
            waiting -= 1; told += 1
            return true
        })
        _ = await deliver(delivery, Self.notices(20))
        XCTAssertEqual(told, 20)
        XCTAssertEqual(most, 8)
    }

    /// However long the first takes, the second does not overtake it.
    func testTwoMessagesToOneHolderKeepTheirOrder() async {
        var log: [String] = []
        let delivery = makeDelivery(runner: FakeRunner(), inject: { _, text, _ in
            log.append("start \(text)")
            if text == "first" { try? await Task.sleep(for: .milliseconds(60)) }
            log.append("end \(text)")
            return true
        })
        _ = await deliver(delivery, [.inject(agent: "BlueFalcon", bead: "b1", text: "first"),
                                     .inject(agent: "BlueFalcon", bead: "b2", text: "second")])
        XCTAssertEqual(log, ["start first", "end first", "start second", "end second"])
    }

    /// `br` gives its reasons on stderr.
    func testAFailedCommentSaysWhy() async {
        let runner = FakeRunner()
        runner.responses["br comments"] = ("", 3)
        runner.stderr["br comments"] = "\nError: Issue not found: b1\nHint: run br list\n"
        let warnings = await deliver(makeDelivery(runner: runner), [.comment(agent: "BlueFalcon", bead: "b1", text: "x")])
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings.first?.hasSuffix("failed (exit 3): Error: Issue not found: b1") == true, "\(warnings)")
    }

    func testAFailedReclaimKeepsItsLocksAndWarns() async {
        let runner = FakeRunner()
        runner.responses["br update"] = ("issue is locked", 1)
        var freed: [String] = []
        let delivery = makeDelivery(runner: runner, releaseLocks: { freed.append($0) })

        let warnings = await deliver(delivery, [.reclaim(bead: "b1", agent: "BlueFalcon", reason: "why")])

        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings.first?.contains("issue is locked") == true, "\(warnings)")
        XCTAssertEqual(freed, [], "its holder still holds the task")
    }

    func testInjectAfterAFailedReclaimGetsANeutralTextInstead() async throws {
        let runner = FakeRunner()
        runner.responses["br update"] = ("issue is locked", 1)
        var seenText: String?
        let delivery = makeDelivery(runner: runner, inject: { _, text, _ in seenText = text; return true })

        _ = await deliver(delivery, [.reclaim(bead: "b1", agent: "BlueFalcon", reason: "why"),
                                     .inject(agent: "BlueFalcon", bead: "b1", text: Self.stop)])

        let text = try XCTUnwrap(seenText)
        XCTAssertFalse(text.contains("has been reclaimed"), text)
        XCTAssertTrue(text.contains("could not reclaim"), text)
        XCTAssertTrue(text.hasPrefix("Stop work on b1: why."), text)
    }

    /// The comment that stands in for a failed inject is as honest about the reclaim.
    func testTheCommentAfterAFailedReclaimAndAFailedInjectDoesNotClaimTheReclaim() async throws {
        let runner = FakeRunner()
        runner.responses["br update"] = ("issue is locked", 1)
        _ = await deliver(makeDelivery(runner: runner, inject: { _, _, _ in false }), Self.planned(.invalidating, live: true))

        let body = try XCTUnwrap(runner.comments.first)
        XCTAssertTrue(body.hasPrefix(prefix + "For BlueFalcon: Stop work on b1"), body)
        XCTAssertFalse(body.contains("has been reclaimed"), body)
        XCTAssertTrue(body.contains("could not reclaim"), body)
    }

    func testInjectAfterASuccessfulReclaimKeepsThePlannedText() async {
        var seenText: String?
        let delivery = makeDelivery(runner: FakeRunner(), inject: { _, text, _ in seenText = text; return true })

        _ = await deliver(delivery, [.reclaim(bead: "b1", agent: "BlueFalcon", reason: "why"),
                                     .inject(agent: "BlueFalcon", bead: "b1", text: Self.stop)])

        XCTAssertEqual(seenText, Self.stop)
    }

    // MARK: - Inject tokens

    func testInjectIsCalledWithTheDeterministicToken() async throws {
        var seen: (String, String, UUID)?
        let delivery = makeDelivery(runner: FakeRunner(), inject: { seen = ($0, $1, $2); return true })

        let warnings = await deliver(delivery, [.inject(agent: "BlueFalcon", bead: "b1", text: "hello")])

        XCTAssertEqual(warnings, [])
        let (agent, text, token) = try XCTUnwrap(seen)
        XCTAssertEqual(agent, "BlueFalcon")
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(token, IntakeDelivery.injectToken(intake: intakeID, bead: "b1"))
    }

    /// `submitPrompt` drops a repeated token as a retry, so two different messages about one task
    /// in one release must not share one.
    func testASecondInjectForTheSameTaskIsNotDroppedAsARetry() async {
        var tokens: [UUID] = []
        let delivery = makeDelivery(runner: FakeRunner(), inject: { tokens.append($2); return true })
        let actions: [DeliveryAction] = [.inject(agent: "BlueFalcon", bead: "b1", text: "adjust"),
                                         .inject(agent: "BlueFalcon", bead: "b1", text: "stop")]
        _ = await deliver(delivery, actions)
        XCTAssertEqual(Set(tokens).count, 2)
        _ = await deliver(delivery, actions)
        XCTAssertEqual(Set(tokens).count, 2, "a retried release still repeats each message's own token")
    }

    func testInjectTokenIsStableAndDiffersPerTask() {
        let t1 = IntakeDelivery.injectToken(intake: intakeID, bead: "b1")
        let t2 = IntakeDelivery.injectToken(intake: intakeID, bead: "b1")
        let t3 = IntakeDelivery.injectToken(intake: intakeID, bead: "b2")
        XCTAssertEqual(t1, t2)
        XCTAssertNotEqual(t1, t3)
    }
}
