import FleetKit
import XCTest

/// `intake edit|link|unlink|undo`: the parse, the task named by id or title through the review
/// read, the one `intake.reviewEdit` each sends, and how a refusal is worded.
final class IntakeEditCommandTests: XCTestCase {
    private let intake = UUID()
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?

    private func parse(_ s: String...) throws -> CLICommand { try CLIArguments.parse(s).command }

    private let tasks = [
        WireReviewTask(op: 0, id: "new:n1", title: "First", origin: "new"),
        WireReviewTask(op: 1, id: "new:n2", title: "Second", origin: "new", shownID: "fd-2"),
        WireReviewTask(op: 2, id: "new:n3", title: "Twin", origin: "new"),
        WireReviewTask(op: 3, id: "new:n4", title: "Twin", origin: "new"),
        WireReviewTask(op: 4, id: "new:n5", title: "Gone", origin: "new", isDropped: true),
        WireReviewTask(op: 5, id: "new:n6", title: "Gone", origin: "new"),
    ]

    // MARK: - parsing

    func testEditParsesFieldsTaskAndToken() throws {
        let token = UUID()
        XCTAssertEqual(
            try parse("intake", "edit", intake.uuidString, "Add the cache", "--field", "estimate=45", "--field", "title=A = B",
                      "--field", "acceptance=", "--token", token.uuidString),
            .intakeEdit(IntakeEditCommand(intake: intake.uuidString, action: .set(fields: ["estimate": "45", "title": "A = B", "acceptance": ""]),
                                          task: "Add the cache", token: token)))
    }

    func testLinkUnlinkAndUndoParse() throws {
        XCTAssertEqual(try parse("intake", "link", intake.uuidString, "a", "--needs", "b"),
                       .intakeEdit(IntakeEditCommand(intake: intake.uuidString, action: .link, task: "a", other: "b")))
        XCTAssertEqual(try parse("intake", "unlink", intake.uuidString, "a", "--needs", "b"),
                       .intakeEdit(IntakeEditCommand(intake: intake.uuidString, action: .unlink, task: "a", other: "b")))
        XCTAssertEqual(try parse("intake", "undo", intake.uuidString), .intakeEdit(IntakeEditCommand(intake: intake.uuidString, action: .undo)))
        XCTAssertEqual(try parse("intake", "redo", intake.uuidString), .intakeEdit(IntakeEditCommand(intake: intake.uuidString, action: .redo)))
    }

    func testBadEditsAreUsageErrors() {
        let id = intake.uuidString
        for args in [["edit", id, "t"], ["edit", id, "t", "--field", "title"], ["edit", id, "t", "--field", "=x"],
                     ["edit", id, "t", "--field", "colour=red"], ["edit", id, "t", "--field", "title=a", "--field", "title=b"],
                     ["edit", id],
                     ["link", id, "a"], ["link", id, "a", "--needs", "b", "--needs", "c"], ["link", id, "--needs", "b"],
                     ["undo", id, "extra"], ["redo", id, "extra"], ["redo"], ["undo", id, "--token", "nope"], ["unlink", id, "a", "--field", "title=x"]] {
            XCTAssertThrowsError(try CLIArguments.parse(["intake"] + args), "\(args)")
        }
    }

    func testEveryVerbHasAPage() {
        for verb in ["edit", "link", "unlink", "undo", "redo"] {
            XCTAssertEqual(CLIHelp.topic(for: ["intake", verb]), "intake \(verb)")
            XCTAssertTrue(CLIHelp.text(for: "intake \(verb)").hasPrefix("flightdeck intake \(verb) — "))
        }
    }

    // MARK: - naming a task

    func testATaskIsNamedByNodeIDShownIDOrExactTitle() {
        XCTAssertEqual(try? IntakeEditResolver.task("new:n1", in: tasks).get().op, 0)
        XCTAssertEqual(try? IntakeEditResolver.task("fd-2", in: tasks).get().op, 1)
        XCTAssertEqual(try? IntakeEditResolver.task("Second", in: tasks).get().op, 1)
        XCTAssertEqual(try? IntakeEditResolver.task("Gone", in: tasks).get().op, 5, "the kept one of two same-titled")
        XCTAssertEqual(IntakeEditResolver.task("first", in: tasks), .failure(.notFound("first")), "exact, not fuzzy")
        guard case .failure(.ambiguous("Twin", let twins)) = IntakeEditResolver.task("Twin", in: tasks) else { return XCTFail() }
        XCTAssertEqual(twins.map(\.id), ["new:n3", "new:n4"])
    }

    // MARK: - running

    private func run(_ args: [String], json: Bool = true) -> (FakeTransport, CLIRunner) {
        let t = FakeTransport()
        let invocation = (try? CLIArguments.parse(args)) ?? CLIInvocation(command: .help())
        let r = CLIRunner(invocation: invocation, transport: t, context: CLIContext(selfID: nil, cwd: "/", json: json, isTTY: !json),
                          out: { self.out.append($0) }, err: { self.err.append($0) }, finish: { self.code = $0 },
                          schedule: { _, _ in })
        r.run()
        let summary = WireIntakeSummary(id: intake, title: "Ship it", state: "review", needsAttention: false, createdAt: Date(timeIntervalSince1970: 0))
        t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [WireProject(id: UUID(), name: "app", path: "/w/a", intakes: [summary])]), reason: .initial))
        return (t, r)
    }

    private func review(_ cid: Int) -> ServerFrame {
        .intakeReview(cid: cid, WireReleaseReview(state: "review", summary: "", canRelease: false, releaseButton: "",
                                                  confirmation: "", canSendBack: false, tasks: tasks))
    }

    func testEditReadsTheReviewThenSendsTheNodeIDsAndFinishesOnAck() {
        let token = UUID()
        let (t, _) = run(["intake", "edit", intake.uuidString, "Second", "--field", "estimate=45", "--token", token.uuidString])
        guard case .req(let read, .intakeReview(intake)) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(review(read))
        guard case .cmd(let cid, .intakeReviewEdit(intake, token, "set", "new:n2", let fields, nil)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(fields, ["estimate": "45"])
        XCTAssertNil(code)
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(out.joined().contains("\"ok\""))
    }

    func testLinkSendsBothNodeIDsAndUndoSendsNoRead() {
        let (t, _) = run(["intake", "link", intake.uuidString, "First", "--needs", "fd-2"], json: false)
        guard case .req(let read, _) = t.sent.last else { return XCTFail() }
        t.push(review(read))
        guard case .cmd(let cid, .intakeReviewEdit(_, _, "link", "new:n1", nil, "new:n2")) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.ack(cid: cid))
        XCTAssertEqual(out, ["First now needs Second"])

        let (u, _) = run(["intake", "undo", intake.uuidString])
        guard case .cmd(_, .intakeReviewEdit(_, _, "undo", nil, nil, nil)) = u.sent.last else { return XCTFail("\(u.sent)") }
        let (r, _) = run(["intake", "redo", intake.uuidString])
        guard case .cmd(_, .intakeReviewEdit(_, _, "redo", nil, nil, nil)) = r.sent.last else { return XCTFail("\(r.sent)") }
    }

    func testTheIntakeIsNamedByTitleOrPrefix() {
        for name in ["Ship it", String(intake.uuidString.prefix(6))] {
            let (t, _) = run(["intake", "undo", name])
            guard case .cmd(_, .intakeReviewEdit(intake, _, "undo", nil, nil, nil)) = t.sent.last else { return XCTFail("\(name): \(t.sent)") }
        }
        let (t, _) = run(["intake", "undo", "Nope"])
        XCTAssertEqual(code, 2)
        XCTAssertEqual(t.sent.count, 0)
    }

    func testAFreshTokenEachInvocationUnlessGiven() {
        let tokens = (0..<2).compactMap { _ -> UUID? in
            let (t, _) = run(["intake", "undo", intake.uuidString])
            if case .cmd(_, .intakeReviewEdit(_, let token, _, _, _, _)) = t.sent.last { return token }
            return nil
        }
        XCTAssertEqual(tokens.count, 2)
        XCTAssertNotEqual(tokens[0], tokens[1])
    }

    func testARefusalIsOneSentenceOnStderrAndTheCodeInJSON() {
        let (t, _) = run(["intake", "link", intake.uuidString, "First", "--needs", "Second"])
        guard case .req(let read, _) = t.sent.last else { return XCTFail() }
        t.push(review(read))
        guard case .cmd(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.err(cid: cid, code: "cycle"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: That dependency would make the plan go round in a circle."])
        XCTAssertTrue(out.joined().contains("\"code\" : \"cycle\"") || out.joined().contains("\"code\":\"cycle\""), "\(out)")
    }

    func testAnUnknownOrAmbiguousTaskIsExitTwoAndSendsNothing() {
        let (t, _) = run(["intake", "edit", intake.uuidString, "Twin", "--field", "title=x"], json: false)
        guard case .req(let read, _) = t.sent.last else { return XCTFail() }
        t.push(review(read))
        XCTAssertEqual(code, 2)
        XCTAssertEqual(t.sent.count, 1, "only the read went out")
        XCTAssertTrue(err.joined().contains("new:n3") && err.joined().contains("new:n4"))
    }

    func testAnIntakeNotInReviewIsRefusedOnTheRead() {
        let (t, _) = run(["intake", "edit", intake.uuidString, "First", "--field", "title=x"], json: false)
        guard case .req(let read, _) = t.sent.last else { return XCTFail() }
        t.push(.err(cid: read, code: "intake_moved_on"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: " + IntakeRefusal.sentence(code: "intake_moved_on", message: nil)])
    }

    func testASentenceFromThePlansOwnChecksIsShownAsItCame() {
        XCTAssertEqual(IntakeRefusal.sentence(code: RoundsRefusal.prefix + "a task's time estimate of 0 minutes is out of range", message: nil),
                       "a task's time estimate of 0 minutes is out of range")
        XCTAssertEqual(IntakeRefusal.sentence(code: "cycle", message: nil), "That dependency would make the plan go round in a circle.")
    }
}
