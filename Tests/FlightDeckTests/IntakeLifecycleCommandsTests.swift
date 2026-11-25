import FleetKit
import XCTest

/// `intake discard|archive|unarchive` and `project flight-control`: parsing, then what each sends,
/// prints and exits with, through the real `CLIRunner` over `FakeTransport`. Nothing here reaches a
/// real intake: the transport is a double.
final class IntakeLifecycleCommandsTests: XCTestCase {
    private let id = UUID()
    private let token = UUID()
    private let project = UUID()
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?

    private func parse(_ s: String...) throws -> CLICommand { try CLIArguments.parse(s).command }

    private func run(_ args: String..., json: Bool = false, transport: FakeTransport) -> CLIRunner {
        let invocation = (try? CLIArguments.parse(args)) ?? CLIInvocation(command: .help())
        let r = CLIRunner(invocation: invocation, transport: transport,
                          context: CLIContext(selfID: nil, cwd: "/w/a", json: json, isTTY: false),
                          out: { self.out.append($0) }, err: { self.err.append($0) },
                          finish: { self.code = $0 }, schedule: { _, _ in })
        r.run()
        let summary = WireIntakeSummary(id: id, title: "Plan", state: "review", needsAttention: false, createdAt: Date(timeIntervalSince1970: 0))
        transport.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [WireProject(id: project, name: "a", path: "/w/a", intakes: [summary])]),
                                 reason: .initial))
        return r
    }

    // MARK: parsing

    func testDiscardArchiveAndUnarchiveParseAFullID() throws {
        XCTAssertEqual(try parse("intake", "discard", id.uuidString), .lifecycle(.discard(intake: id.uuidString, confirmed: false, token: nil)))
        XCTAssertEqual(try parse("intake", "discard", id.uuidString, "--yes"), .lifecycle(.discard(intake: id.uuidString, confirmed: true, token: nil)))
        XCTAssertEqual(try parse("intake", "archive", id.uuidString), .lifecycle(.archive(intake: id.uuidString, confirmed: false, token: nil)))
        XCTAssertEqual(try parse("intake", "archive", id.uuidString, "--yes"), .lifecycle(.archive(intake: id.uuidString, confirmed: true, token: nil)))
        XCTAssertEqual(try parse("intake", "unarchive", id.uuidString, "--token", token.uuidString),
                       .lifecycle(.unarchive(id: id, token: token)))
    }

    func testTheIntakeVerbsRefuseWhatTheyDoNotTake() {
        XCTAssertThrowsError(try parse("intake", "discard"))
        XCTAssertThrowsError(try parse("intake", "unarchive", "not-a-uuid"), "an archived intake is not in the snapshot to resolve against")
        XCTAssertThrowsError(try parse("intake", "unarchive", id.uuidString, "--yes"), "--yes is for discard and archive")
        XCTAssertThrowsError(try parse("intake", "archived"))
        XCTAssertThrowsError(try parse("intake", "archived", "a", "--yes"))
        XCTAssertThrowsError(try parse("intake", "archive", id.uuidString, "--token", "nope"))
        XCTAssertThrowsError(try parse("intake", "unarchive", id.uuidString, "--bogus"))
    }

    func testFlightControlParsesOnAndOff() throws {
        XCTAssertEqual(try parse("project", "flight-control", "a", "on"), .lifecycle(.flightControl(project: "a", enabled: true)))
        XCTAssertEqual(try parse("project", "flight-control", ".", "off"), .lifecycle(.flightControl(project: ".", enabled: false)))
        XCTAssertEqual(try parse("project", "flight-control", ".", "off", "--yes"), .lifecycle(.flightControl(project: ".", enabled: false, confirmed: true)))
        XCTAssertThrowsError(try parse("project", "flight-control", ".", "on", "--yes"), "--yes is for off")
        XCTAssertThrowsError(try parse("project", "flight-control", "a"))
        XCTAssertThrowsError(try parse("project", "flight-control", "a", "maybe"))
        XCTAssertThrowsError(try parse("project", "frobnicate"))
        XCTAssertThrowsError(try parse("project"))
    }

    func testEveryVerbHasAPage() {
        for topic in ["intake discard", "intake archive", "intake archived", "intake unarchive", "project flight-control"] {
            XCTAssertEqual(CLIHelp.topic(for: topic.split(separator: " ").map(String.init)), topic)
            XCTAssertTrue(CLIHelp.text(for: topic).hasPrefix("flightdeck \(topic) — "), topic)
        }
    }

    // MARK: running

    func testDiscardWithYesSendsOneCommandWithAFreshTokenAndExitsZero() throws {
        let t = FakeTransport()
        _ = run("intake", "discard", id.uuidString, "--yes", transport: t)
        guard case .cmd(let cid, .intakeDiscard(let sentID, let sentToken))? = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(sentID, id)
        XCTAssertNotEqual(sentToken, token)
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(err.isEmpty)
    }

    func testAGivenTokenIsTheOneSent() throws {
        let t = FakeTransport()
        _ = run("intake", "archive", id.uuidString, "--token", token.uuidString, transport: t)
        XCTAssertEqual(t.sent.last, .cmd(cid: 1, .intakeArchive(id: id, token: token)))
    }

    func testArchiveWithYesSendsTheStopFlag() {
        let t = FakeTransport()
        _ = run("intake", "archive", id.uuidString, "--yes", "--token", token.uuidString, transport: t)
        XCTAssertEqual(t.sent.last, .cmd(cid: 1, .intakeArchive(id: id, token: token, stopRunning: true)))
    }

    /// A running round is the app's "Stop and archive?": the Mac refuses `round_running` and
    /// changes nothing; the person at a terminal answers it, and a script without --yes cannot.
    func testARunningRoundWithNoTerminalIsRefusedWithExitTwoAndNothingArchived() {
        var sent: [FleetCommand] = []
        var handlers: [Int: (ServerFrame) -> Void] = [:]
        let hooks = LifecycleRunnerHooks(
            send: { sent.append($0); return sent.count }, expect: { handlers[$0] = $1 },
            out: { _ in }, err: { self.err.append($0) }, finish: { self.code = $0 }, resolveProject: { _ in nil }, resolveIntake: { UUID(uuidString: $0) })
        LifecycleCommandRunner(command: .archive(intake: id.uuidString, confirmed: false, token: nil), wantsJSON: false, hooks: hooks).start()
        handlers[1]?(.err(cid: 1, code: "round_running"))
        XCTAssertEqual(code, 2)
        XCTAssertEqual(sent.count, 1, "no second command")
        XCTAssertTrue(err.joined().contains("--yes"), "\(err)")
    }

    func testARunningRoundAsksAndResendsWithTheSameTokenOnYes() {
        var asked: String?
        var sent: [FleetCommand] = []
        var handlers: [Int: (ServerFrame) -> Void] = [:]
        let hooks = LifecycleRunnerHooks(
            send: { sent.append($0); return sent.count }, expect: { handlers[$0] = $1 },
            out: { _ in }, err: { self.err.append($0) }, finish: { self.code = $0 }, resolveProject: { _ in nil }, resolveIntake: { UUID(uuidString: $0) },
            confirm: { asked = $0; return true }, newToken: { self.token })
        LifecycleCommandRunner(command: .archive(intake: id.uuidString, confirmed: false, token: nil), wantsJSON: false, hooks: hooks).start()
        XCTAssertEqual(sent, [.intakeArchive(id: id, token: token)])
        handlers[1]?(.err(cid: 1, code: "round_running"))
        XCTAssertEqual(asked?.contains("Stop it and archive"), true)
        XCTAssertEqual(sent.last, .intakeArchive(id: id, token: token, stopRunning: true))
        XCTAssertNil(code, "waits for the second answer")
        handlers[2]?(.ack(cid: 2))
        XCTAssertEqual(code, 0)
    }

    func testTurningOffAsksFirstAndNeedsAYesWithoutATerminal() {
        func runner(confirm: @escaping (String) -> Bool, confirmed: Bool, enabled: Bool = false, asked: @escaping (String) -> Void = { _ in }) -> [FleetCommand] {
            var sent: [FleetCommand] = []
            let hooks = LifecycleRunnerHooks(
                send: { sent.append($0); return sent.count }, expect: { _, _ in },
                out: { _ in }, err: { self.err.append($0) }, finish: { self.code = $0 },
                resolveProject: { _ in self.project }, resolveIntake: { UUID(uuidString: $0) }, confirm: { asked($0); return confirm($0) })
            LifecycleCommandRunner(command: .flightControl(project: "a", enabled: enabled, confirmed: confirmed), wantsJSON: false, hooks: hooks).start()
            return sent
        }
        XCTAssertTrue(runner(confirm: { _ in false }, confirmed: false).isEmpty, "no terminal: nothing sent")
        XCTAssertEqual(code, 2)
        XCTAssertTrue(err.joined().contains("--yes"))
        var asked: String?
        XCTAssertEqual(runner(confirm: { _ in true }, confirmed: false, asked: { asked = $0 }), [.setFlightControl(project: project, enabled: false)])
        XCTAssertTrue(asked?.contains("tasks it claimed go back to open") == true, "the desktop's warning is on the prompt")
        XCTAssertEqual(runner(confirm: { _ in false }, confirmed: true), [.setFlightControl(project: project, enabled: false)], "--yes skips the question")
        asked = nil
        XCTAssertEqual(runner(confirm: { _ in false }, confirmed: false, enabled: true, asked: { asked = $0 }), [.setFlightControl(project: project, enabled: true)])
        XCTAssertNil(asked, "on stays unconfirmed")
    }

    func testARunningRoundAnsweredNoSendsNothingMore() {
        var sent: [FleetCommand] = []
        var handlers: [Int: (ServerFrame) -> Void] = [:]
        let hooks = LifecycleRunnerHooks(
            send: { sent.append($0); return sent.count }, expect: { handlers[$0] = $1 },
            out: { _ in }, err: { self.err.append($0) }, finish: { self.code = $0 }, resolveProject: { _ in nil }, resolveIntake: { UUID(uuidString: $0) },
            confirm: { _ in false })
        LifecycleCommandRunner(command: .archive(intake: id.uuidString, confirmed: false, token: nil), wantsJSON: false, hooks: hooks).start()
        handlers[1]?(.err(cid: 1, code: "round_running"))
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(code, 2)
    }

    func testArchivedListsTheProjectsArchivedIntakes() {
        XCTAssertEqual(try parse("intake", "archived", "a"), .lifecycle(.archived(project: "a")))
        let t = FakeTransport()
        _ = run("intake", "archived", "a", transport: t)
        XCTAssertEqual(t.sent.last, .req(cid: 1, .intakeArchived(project: project)))
        t.push(.archivedIntakes(cid: 1, [WireArchivedIntake(id: id, title: "Plan", state: "released", archivedAt: nil)]))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(out.joined().contains(id.uuidString), "\(out)")
    }

    /// No terminal to ask is a no, never a yes: a script that forgot `--yes` discards nothing.
    func testDiscardWithoutYesAndNoTerminalSendsNothing() {
        let hooks = LifecycleRunnerHooks(
            send: { _ in XCTFail("sent"); return 0 }, expect: { _, _ in }, out: { self.out.append($0) },
            err: { self.err.append($0) }, finish: { self.code = $0 }, resolveProject: { _ in nil }, resolveIntake: { UUID(uuidString: $0) })
        LifecycleCommandRunner(command: .discard(intake: id.uuidString, confirmed: false, token: nil), wantsJSON: false, hooks: hooks).start()
        XCTAssertEqual(code, 2)
        XCTAssertTrue(err.joined().contains("--yes"), "\(err)")
    }

    func testDiscardAsksAndDoesNothingOnNo() {
        var asked: String?
        let hooks = LifecycleRunnerHooks(
            send: { _ in XCTFail("sent"); return 0 }, expect: { _, _ in }, out: { _ in },
            err: { self.err.append($0) }, finish: { self.code = $0 }, resolveProject: { _ in nil }, resolveIntake: { UUID(uuidString: $0) },
            confirm: { asked = $0; return false })
        LifecycleCommandRunner(command: .discard(intake: id.uuidString, confirmed: false, token: nil), wantsJSON: false, hooks: hooks).start()
        XCTAssertEqual(asked?.contains("Nothing already written to tasks is undone."), true)
        XCTAssertEqual(code, 2)
    }

    func testDiscardAsksAndSendsOnYes() {
        var sent: FleetCommand?
        let hooks = LifecycleRunnerHooks(
            send: { sent = $0; return 1 }, expect: { _, _ in }, out: { _ in }, err: { _ in },
            finish: { self.code = $0 }, resolveProject: { _ in nil }, resolveIntake: { UUID(uuidString: $0) }, confirm: { _ in true }, newToken: { self.token })
        LifecycleCommandRunner(command: .discard(intake: id.uuidString, confirmed: false, token: nil), wantsJSON: false, hooks: hooks).start()
        XCTAssertEqual(sent, .intakeDiscard(id: id, token: token))
    }

    func testARefusalIsOneSentenceOnStderrAndExitOne() throws {
        let t = FakeTransport()
        _ = run("intake", "discard", id.uuidString, "--yes", transport: t)
        t.push(.err(cid: 1, code: "intake_released"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: " + IntakeRefusal.sentence(code: "intake_released", message: nil)])
        XCTAssertTrue(out.isEmpty, "prose mode prints no JSON")
    }

    func testJSONCarriesTheCodeAsWellAsTheSentence() throws {
        let t = FakeTransport()
        _ = run("intake", "archive", id.uuidString, "--json", transport: t)
        t.push(.err(cid: 1, code: "release_in_progress"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(out, [#"{"code":"release_in_progress","ok":false}"#])
        XCTAssertEqual(err.count, 1)
    }

    func testJSONSuccess() {
        let t = FakeTransport()
        _ = run("intake", "unarchive", id.uuidString, "--json", transport: t)
        t.push(.ack(cid: 1))
        XCTAssertEqual(out, [#"{"ok":true}"#])
        XCTAssertEqual(code, 0)
    }

    func testFlightControlResolvesTheProjectAndSendsTheState() {
        let t = FakeTransport()
        _ = run("project", "flight-control", "a", "on", transport: t)
        XCTAssertEqual(t.sent.last, .cmd(cid: 1, .setFlightControl(project: project, enabled: true)))
        t.push(.err(cid: 1, code: "flight_control_setup_failed", message: "am guard install failed"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: am guard install failed"])
    }

    func testFlightControlForAnUnknownProjectSendsNothingAndIsAUsageError() {
        let t = FakeTransport()
        _ = run("project", "flight-control", "nope", "off", "--yes", transport: t)
        XCTAssertTrue(t.sent.isEmpty)
        XCTAssertEqual(code, 2)
    }
}
