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
    var throwing = false
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        argv.append([exe] + args)
        if throwing { throw Broken() }
        let key = ([exe] + args.prefix(1)).joined(separator: " ")
        return responses[key] ?? ("", 0)
    }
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
        await delivery.deliver(actions, project: "/tmp/proj", intakeID: intakeID)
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
        XCTAssertEqual(runner.argv, [["br", "update", "b1", "--status", "open", "--assignee", "",
                                      "--actor", "flightdeck-intake:\(intakeID.uuidString)"]])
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
