import FleetKit
import XCTest
@testable import FlightDeck
@testable import FlightDeckCLI

/// `flightdeck bug-report`: what it takes, what it asks the app, what it prints, and who may ask.
@MainActor
final class BugReportCLITests: XCTestCase {
    private let project = UUID(), tab = UUID()
    private var out: [String] = [], err: [String] = []
    private var code: Int32?

    private func parse(_ args: [String], file: String = "It broke.\n") throws -> CLICommand {
        try CLIArguments.parse(args, input: CLIInputs.MessageSource(
            readFile: { path in
                guard path == "/r.md" else { throw CLIUsageError("no") }
                return file
            },
            readStdin: { "from stdin\n" })).command
    }

    private func open(_ extra: String..., title: String = "T", path: String = "/r.md") -> [String] {
        ["bug-report", "open", "--kind", "bug", "--area", "tabs", "--title", title, "--description-file", path] + extra
    }

    private func message(_ args: [String], file: String = "d") -> String? {
        do { _ = try parse(args, file: file); return nil } catch { return (error as? CLIUsageError)?.message }
    }

    // MARK: Parsing

    func testOpenAndStatusParse() throws {
        XCTAssertEqual(try parse(open()), .bugReport(.open(kind: "bug", area: "tabs", title: "T", description: "It broke.", intake: nil, session: nil)))
        XCTAssertEqual(try parse(open("--intake", "Billing", "--session", "self", path: "-")),
                       .bugReport(.open(kind: "bug", area: "tabs", title: "T", description: "from stdin", intake: "Billing", session: "self")))
        let id = UUID()
        XCTAssertEqual(try parse(["bug-report", "status", id.uuidString]), .bugReport(.status(id: id)))
    }

    /// There is deliberately no verb that sends. The refusal says who can.
    func testNoVerbSends() {
        for verb in ["send", "submit", "approve"] {
            XCTAssertEqual(message(["bug-report", verb]),
                           "bug-report: unknown subcommand \"\(verb)\" (open or status). Only a person can send a report, in the app.")
        }
        XCTAssertTrue(message(open("--send"))?.hasPrefix("bug-report open: unknown flag \"--send\"") == true)
    }

    func testEachMistakeIsNamed() {
        XCTAssertEqual(message(["bug-report", "open"]), "bug-report open: --kind is required: bug or struggle")
        XCTAssertEqual(message(["bug-report", "open", "--kind", "praise"]), "bug-report open: --kind must be bug or struggle, got \"praise\"")
        XCTAssertEqual(message(["bug-report", "open", "--kind", "bug", "--area", "moon"]),
                       "bug-report open: --area must be planning, tasks, tabs, phone, hosts, guided or other, got \"moon\"")
        XCTAssertEqual(message(open(title: String(repeating: "a", count: 201))),
                       "bug-report open: The title is 201 characters long. The limit is 200.")
        XCTAssertEqual(message(open(), file: String(repeating: "a", count: 5_001)),
                       "bug-report open: The description is 5001 characters long. The limit is 5000.")
        XCTAssertNil(message(open(), file: String(repeating: "a", count: 5_000) + "\n"))
        XCTAssertEqual(message(open(), file: " \n"), "bug-report open: The description is empty.")
        XCTAssertEqual(message(open(path: "/none")), "bug-report open: cannot read the description from /none")
        XCTAssertEqual(message(["bug-report", "status", "abcd"]),
                       "bug-report status: requires the full id bug-report open printed, got \"abcd\"")
    }

    // MARK: Running

    private func run(_ command: CLICommand, json: Bool = false) -> FakeTransport {
        let t = FakeTransport()
        let runner = CLIRunner(invocation: CLIInvocation(command: command, json: json), transport: t,
                               context: CLIContext(selfID: tab, cwd: "/w/a", json: false, isTTY: false),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { _, _ in })
        runner.run()
        t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [
            WireProject(id: project, name: "a", path: "/w/a", sessions: [WireSession(id: tab, title: "alpha", agent: "claude", activity: "idle")]),
        ]), reason: .initial))
        return withExtendedLifetime(runner) { held.append(runner); return t }
    }
    private var held: [CLIRunner] = []

    func testOpenPrintsTheIdAloneAndTheNoteOnStderr() throws {
        let t = run(try parse(open("--session", "alpha")))
        guard case .req(let cid, .bugReportOpen(let sent)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(sent, WireBugReportDraft(kind: "bug", area: "tabs", title: "T", description: "It broke.", session: tab))
        let id = UUID()
        t.push(.bugReport(cid: cid, WireBugReport(id: id, state: "drafted")))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, [id.uuidString])
        XCTAssertEqual(err, ["flightdeck: Flight Deck is asking the person whether to send it; nothing is sent unless they press Send"])
    }

    /// A missing intake is worth a report, so a full id is not checked against the fleet.
    func testAFullIdNeedNotBeInTheFleet() throws {
        let gone = UUID()
        let t = run(try parse(open("--intake", gone.uuidString, "--session", gone.uuidString)))
        guard case .req(_, .bugReportOpen(let sent)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(sent.intake, gone.uuidString)
        XCTAssertEqual(sent.session, gone)
    }

    func testStatusPrintsTheStateAndTheReference() throws {
        let id = UUID()
        for (state, reference, line) in [("drafted", nil, "drafted"), ("sent", "FD-ABC123", "sent FD-ABC123"), ("declined", nil, "declined")] {
            out = []
            let t = run(.bugReport(.status(id: id)))
            guard case .req(let cid, .bugReportStatus(id: id)) = t.sent.last else { return XCTFail("\(t.sent)") }
            t.push(.bugReport(cid: cid, WireBugReport(id: id, state: state, reference: reference)))
            XCTAssertEqual(out, [line])
        }
        out = []
        let t = run(.bugReport(.status(id: id)), json: true)
        guard case .req(let cid, _) = t.sent.last else { return XCTFail("\(t.sent)") }
        let report = WireBugReport(id: id, state: "sent", reference: "FD-ABC123")
        t.push(.bugReport(cid: cid, report))
        XCTAssertEqual(try JSONDecoder().decode(WireBugReport.self, from: Data(out.joined().utf8)), report)
    }

    func testARefusalIsTheAppsSentenceAndExitOne() throws {
        let t = run(try parse(open()))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.err(cid: cid, code: "declined", message: "The person said no."))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: The person said no."])
    }

    // MARK: Who may ask

    func testScope() {
        let me = UUID(), other = UUID()
        func open(_ session: UUID?) -> FleetRequest {
            .bugReportOpen(WireBugReportDraft(kind: "bug", area: "tabs", title: "t", description: "d", session: session))
        }
        for level in ControlScopeLevel.allCases {
            XCTAssertTrue(ControlScope.permits(open(other), level: level, caller: .human), "\(level)")
            XCTAssertFalse(ControlScope.permits(open(nil), level: level, caller: .invalid), "\(level)")
            XCTAssertFalse(ControlScope.permits(open(nil), level: level, caller: .intakeRunner(UUID())), "\(level)")
            XCTAssertTrue(ControlScope.permits(.bugReportStatus(id: UUID()), level: level, caller: .session(me)), "\(level)")
            XCTAssertFalse(ControlScope.permits(.bugReportStatus(id: UUID()), level: level, caller: .invalid), "\(level)")
        }
        XCTAssertTrue(ControlScope.permits(open(other), level: .full, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(open(nil), level: .ownSession, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(open(me), level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(open(other), level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(open(nil), level: .readOnly, caller: .session(me)), "read only means no writes")
    }

    /// Over the real control socket: the tab is read from its token, the answer names the draft,
    /// and another tab is told nothing about it.
    func testADraftRoundTripsOverTheControlSocket() async throws {
        let harness = FleetTestHarness()
        harness.service.scopeLevel = { .full }
        let path = "/tmp/fdbug-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop(); unlink(path) }

        func ask(_ request: FleetRequest, as tab: UUID) async throws -> ServerFrame {
            let client = FleetClient(localCaller: ControlEnvironment.token(for: tab, secret: harness.service.controlSecret))
            defer { client.disconnect() }
            var cid: Int?, reply: ServerFrame?
            let ready = XCTestExpectation(description: "snapshot"); ready.assertForOverFulfill = false
            let answered = XCTestExpectation(description: "reply")
            client.onFrame = { frame in
                if case .snapshot = frame { ready.fulfill() }
                if let cid, frame.correlationID == cid { reply = frame; answered.fulfill() }
            }
            client.connect(toLocal: path, lastSeq: 0)
            await XCTWaiter().fulfillment(of: [ready], timeout: 5)
            cid = client.send(request)
            await XCTWaiter().fulfillment(of: [answered], timeout: 5)
            return try XCTUnwrap(reply)
        }

        let mine = UUID()
        let draft = WireBugReportDraft(kind: "struggle", area: "planning", title: "t", description: "d")
        guard case .bugReport(_, let report) = try await ask(.bugReportOpen(draft), as: mine) else { return XCTFail("no report") }
        XCTAssertEqual(report.state, "drafted")
        XCTAssertEqual(harness.store.bugReports.records.first?.opener, mine)
        guard case .bugReport(_, let same) = try await ask(.bugReportStatus(id: report.id), as: mine) else { return XCTFail("no status") }
        XCTAssertEqual(same, report)
        guard case .err(_, "unknown_report", _) = try await ask(.bugReportStatus(id: report.id), as: UUID()) else { return XCTFail("not its own") }
        harness.store.bugReports.decline(report.id)
        guard case .err(_, "declined", _) = try await ask(.bugReportOpen(draft), as: mine) else { return XCTFail("asked again after a no") }
    }
}
