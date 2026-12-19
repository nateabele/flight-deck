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
        for (state, reference, line) in [("drafted", nil, "drafted"), ("sent", "FD-K7M2XQ4R", "sent FD-K7M2XQ4R"), ("declined", nil, "declined")] {
            out = []
            let t = run(.bugReport(.status(id: id)))
            guard case .req(let cid, .bugReportStatus(id: id)) = t.sent.last else { return XCTFail("\(t.sent)") }
            t.push(.bugReport(cid: cid, WireBugReport(id: id, state: state, reference: reference)))
            XCTAssertEqual(out, [line])
        }
        out = []
        let t = run(.bugReport(.status(id: id)), json: true)
        guard case .req(let cid, _) = t.sent.last else { return XCTFail("\(t.sent)") }
        let report = WireBugReport(id: id, state: "sent", reference: "FD-K7M2XQ4R")
        t.push(.bugReport(cid: cid, report))
        XCTAssertEqual(try JSONDecoder().decode(WireBugReport.self, from: Data(out.joined().utf8)), report)
    }

    func testARefusalIsTheAppsSentenceAndExitOne() throws {
        let t = run(try parse(open()))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.err(cid: cid, code: "declined", message: "The person said no."))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: The person said no. (declined)"], "with the code the skill and the help go by")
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

    /// Codex's tabs share one process, which holds the token of whichever tab started it. The draft,
    /// and the "no", belong to the tab whose thread asked, or to nobody.
    func testACodexTabsDraftIsItsOwnWhoeverStartedCodex() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bug-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        store.codexIndexURLOverride = folder.appendingPathComponent("session_index.jsonl")
        let adapter = CodexAdapter(rpc: CodexRPC(transport: ScriptedCodex()), rolloutExists: { _ in true })
        // Preferences' own account, not nil: an override nothing finds would start the real codex.
        let account = try XCTUnwrap(preferences.account(for: .codex, project: folder.path)?.id)
        for key in [account, nil] { store.overrideAdapter(adapter, for: .codex, account: key) }
        let codex = try await store.createSession(agent: .codex, in: folder.path, selecting: false).get()
        let thread = try XCTUnwrap(store.session(for: codex)?.pinnedConversationID)

        let harness = FleetTestHarness(store: store)
        harness.service.scopeLevel = { .full }
        let path = "/tmp/fdcdx-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop(); unlink(path) }
        func open(_ area: String, thread: UUID) async throws -> ServerFrame? {
            // A tab that was closed since started codex.
            let token = ControlEnvironment.token(for: UUID(), secret: harness.service.controlSecret)
            let client = FleetClient(localCaller: token + "#codex-thread=" + thread.uuidString.lowercased())
            defer { client.disconnect() }
            var cid: Int?, reply: ServerFrame?, isReady = false
            client.onFrame = { frame in
                if case .snapshot = frame { isReady = true }
                if let cid, frame.correlationID == cid { reply = frame }
            }
            client.connect(toLocal: path, lastSeq: 0)
            _ = await reached { isReady }
            cid = client.send(.bugReportOpen(WireBugReportDraft(kind: "bug", area: area, title: "t", description: "d")))
            _ = await reached { reply != nil }
            return reply
        }

        guard case .bugReport(_, let report)? = try await open("tabs", thread: thread) else { return XCTFail("no draft") }
        XCTAssertEqual(store.bugReports.records.map(\.opener), [codex])
        store.bugReports.decline(report.id)
        guard case .err(_, "declined", _)? = try await open("phone", thread: thread) else { return XCTFail("asked again after a no") }
        guard case .err(_, "out_of_scope", _)? = try await open("phone", thread: UUID()) else { return XCTFail("a thread no tab has is nobody's") }
        XCTAssertEqual(store.bugReports.records.count, 1)
    }
}

/// codex's app-server: one thread, always the same.
private final class ScriptedCodex: CodexTransport {
    var onLine: ((String) -> Void)?
    func send(_ line: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let id = object["id"] as? Int else { return }
        let thread = #"{"thread":{"id":"01a01269-baa6-7493-8d15-8fa21bcb602c","cwd":"/tmp","path":"/r/x.jsonl"}}"#
        onLine?(#"{"id":\#(id),"result":\#(object["method"] as? String == "thread/start" ? thread : "{}")}"#)
    }
}
