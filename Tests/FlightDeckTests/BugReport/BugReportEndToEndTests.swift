import CryptoKit
import FleetKit
import XCTest
@testable import FlightDeck
@testable import FlightDeckCLI

/// A report from an agent's command to the server's shelf and back: the real CLI parser and runner
/// over the real control socket, the real collector on a made-up Mac, the sheet's model, the real
/// sender, and a server on this Mac that keeps the contract. Only the press is a test's.
@MainActor
final class BugReportEndToEndTests: XCTestCase {
    private var fixture: BugReportFixture!
    private var harness: FleetTestHarness!
    private var stub: StubReportServer!
    private var server: ContractServer!
    private let socket = "/tmp/fde2e-\(UUID().uuidString.prefix(8)).sock"
    private var target: Int?, sizeLimit: Int?

    override func setUp() async throws {
        fixture = try BugReportFixture()
        stub = try await StubReportServer.start()
        server = ContractServer()
        stub.respond = { [server] in server!.answer($0) }
        harness = FleetTestHarness()
        harness.service.scopeLevel = { .full }
        var sender = BugReportSender(endpoint: stub.url)
        sender.pause = { _ in }
        harness.store.bugReports.connect(
            ledger: BugReportLedger(url: fixture.root.appendingPathComponent("bug-reports.json")),
            collector: self.fixture.collector(target: self.target, sizeLimit: self.sizeLimit), sender: sender)
        try await harness.service.startLocal(at: URL(fileURLWithPath: socket))
    }

    override func tearDown() async throws {
        harness.store.bugReports.sheet = nil
        harness.service.stop()
        unlink(socket)
        stub.stop()
        try? FileManager.default.removeItem(at: fixture.root)
    }

    private var desk: BugReportDesk { harness.store.bugReports }

    // MARK: Driving it

    private final class Socket: CLITransport {
        var onReady: (() -> Void)? { didSet { client.onReady = onReady } }
        var onFrame: ((ServerFrame) -> Void)? { didSet { client.onFrame = onFrame } }
        var onDisconnect: ((Error?) -> Void)? { didSet { client.onDisconnect = onDisconnect } }
        private let client: FleetClient, path: String
        init(path: String, caller: String?) { self.path = path; client = FleetClient(localCaller: caller) }
        func connect(lastSeq: Int) { client.connect(toLocal: path, lastSeq: lastSeq) }
        func send(_ command: FleetCommand) -> Int { client.send(command) }
        func send(_ request: FleetRequest) -> Int { client.send(request) }
        func send(raw frame: ClientFrame) { client.answer(frame) }
        func disconnect() { client.disconnect() }
    }

    private struct Ran { var status: Int32?; var out: [String] = []; var err: [String] = [] }

    /// `flightdeck <arguments>` in the tab `tab`.
    private func flightdeck(_ arguments: [String], as tab: UUID = BugReportFixture.tab, stdin: String = "") async throws -> Ran {
        let command = try CLIArguments.parse(arguments, input: .init(readFile: { _ in throw CLIUsageError("no file") }, readStdin: { stdin })).command
        let transport = Socket(path: socket, caller: ControlEnvironment.token(for: tab, secret: harness.service.controlSecret))
        defer { transport.disconnect() }
        var ran = Ran()
        let runner = CLIRunner(invocation: CLIInvocation(command: command, json: false), transport: transport,
                               context: CLIContext(selfID: tab, cwd: "/", json: false, isTTY: false),
                               out: { ran.out.append($0) }, err: { ran.err.append($0) }, finish: { ran.status = $0 }, schedule: { _, _ in })
        runner.run()
        let isDone = await reached { ran.status != nil }
        XCTAssertTrue(isDone, "\(arguments)")
        return withExtendedLifetime(runner) { ran }
    }

    private func open(_ area: String = "tasks", as tab: UUID = BugReportFixture.tab) async throws -> Ran {
        try await flightdeck(["bug-report", "open", "--kind", "bug", "--area", area, "--title", "KEEP-title", "--description-file", "-",
                              "--intake", BugReportFixture.intake.uuidString], as: tab, stdin: "KEEP-description of \(BugReportFixture.other)/x.ts\n")
    }

    private func status(_ id: String, as tab: UUID = BugReportFixture.tab) async throws -> [String] { try await flightdeck(["bug-report", "status", id], as: tab).out }

    /// Opens the notice's draft and waits for its files.
    private func review() async throws -> BugReportSheetModel {
        desk.review(try XCTUnwrap(desk.waiting))
        let sheet = try XCTUnwrap(desk.sheet)
        let isReady = await reached(15) { sheet.phase != .collecting && sheet.isRead }
        XCTAssertTrue(isReady)
        return sheet
    }

    private func failure(_ sheet: BugReportSheetModel) async -> String? {
        _ = await reached(15) { sheet.canTryAgain }
        if case .failed(let sentence) = sheet.phase { return sentence }
        return nil
    }

    private func aWhile() async throws { try await Task.sleep(for: .milliseconds(300)) }

    // MARK: The way there

    func testFromAnAgentsCommandToAReference() async throws {
        let opened = try await open()
        XCTAssertEqual(opened.status, 0, "\(opened.err)")
        let id = try XCTUnwrap(opened.out.first)
        XCTAssertNotNil(UUID(uuidString: id))
        let waiting = try await status(id)
        XCTAssertEqual(waiting, ["drafted"])

        let sheet = try await review()
        XCTAssertEqual(sheet.namesStay, "Names or private details inside your title and description, the planning notes and the plan may remain, because Flight Deck removes only those it recognizes.")
        sheet.draft.contact = "me@example.com"
        let isReady = await reached(15) { sheet.canSend }
        XCTAssertTrue(isReady)
        let shown = try Data(contentsOf: try XCTUnwrap(sheet.archive)), listed = sheet.files
        try await aWhile()
        XCTAssertEqual(stub.requests.count, 0, "nothing goes before the press")

        sheet.send()
        let isSent = await reached(15) { if case .sent = sheet.phase { true } else { false } }
        XCTAssertTrue(isSent, "\(sheet.phase)")
        let stored = try XCTUnwrap(server.stored.first)
        XCTAssertEqual(server.stored.count, 1)
        XCTAssertEqual(stored.zip, shown, "the very bytes that were on show")
        XCTAssertEqual((stored.meta["files"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, listed.map(\.name))
        XCTAssertEqual(stored.meta["contact"] as? String, "me@example.com")
        XCTAssertEqual(stored.meta["title"] as? String, "KEEP-title")
        XCTAssertEqual(stored.meta["description"] as? String, "KEEP-description of project-2/….ts", "redacted as the files are")
        XCTAssertEqual(sheet.outgoing.description.map(\.text).joined(), stored.meta["description"] as? String, "and shown so before the press")
        XCTAssertTrue(sheet.isMasked)

        let answered = try await status(id)
        XCTAssertEqual(answered, ["sent \(stored.reference)"])
        sheet.done()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.reports.path), [])
        let again = try await open()
        XCTAssertEqual(again.status, 1)
        XCTAssertEqual(again.err, ["flightdeck: A report about that area was already sent today (\(stored.reference)). Do not offer another. (already_reported)"])
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testDeclined() async throws {
        let opened = try await open(), id = try XCTUnwrap(opened.out.first)
        let sheet = try await review()
        sheet.dontSend()
        XCTAssertNil(desk.sheet)
        let answered = try await status(id)
        XCTAssertEqual(answered, ["declined"])
        let again = try await open("phone")
        XCTAssertEqual(again.status, 1)
        XCTAssertEqual(again.err, ["flightdeck: The person said no to a report from this tab. Do not offer another. (declined)"])
        try await aWhile()
        XCTAssertEqual(stub.requests.count, 0)
    }

    /// Nothing goes when the server comes back, only when the person presses again.
    func testOffline() async throws {
        let opened = try await open(), id = try XCTUnwrap(opened.out.first)
        let sheet = try await review()
        stub.respond = { _ in nil }
        sheet.send()
        let sentence = await failure(sheet)
        XCTAssertEqual(sentence, "Flight Deck could not reach the report server. Check your internet connection.")
        XCTAssertEqual(stub.requests.count, BugReportSender.attempts)
        stub.respond = { [server] in server!.answer($0) }
        try await aWhile()
        XCTAssertEqual(stub.requests.count, BugReportSender.attempts)
        let waiting = try await status(id)
        XCTAssertEqual(waiting, ["drafted"])
        sheet.tryAgain()
        let isSent = await reached(15) { if case .sent = sheet.phase { true } else { false } }
        XCTAssertTrue(isSent)
        XCTAssertEqual(server.stored.count, 1)
    }

    /// The server stored it and the answer was lost. The second press is the same report.
    func testALostAnswerIsOneReport() async throws {
        _ = try await open()
        let sheet = try await review()
        stub.respond = { [server] in _ = server!.answer($0); return nil }
        sheet.send()
        _ = await failure(sheet)
        stub.respond = { [server] in server!.answer($0) }
        sheet.tryAgain()
        let isSent = await reached(15) { if case .sent = sheet.phase { true } else { false } }
        XCTAssertTrue(isSent)
        XCTAssertEqual(server.stored.count, 1)
    }

    func testRefused() async throws {
        let opened = try await open(), id = try XCTUnwrap(opened.out.first)
        let sheet = try await review()
        stub.respond = { _ in (429, #"{"error":"too many reports today; try again tomorrow"}"#, ["Retry-After": "60"]) }
        sheet.send()
        let sentence = await failure(sheet)
        XCTAssertEqual(sentence, "too many reports today; try again tomorrow")
        try await aWhile()
        XCTAssertEqual(stub.requests.count, 1)
        XCTAssertNotNil(sheet.archive, "it can be saved")
        let waiting = try await status(id)
        XCTAssertEqual(waiting, ["drafted"])
    }

    func testAnIdThatCannotBeUsedIsANewReportAndAnotherPress() async throws {
        _ = try await open()
        let sheet = try await review()
        stub.respond = { _ in (409, #"{"error":"this id cannot be used; send the report with a new one"}"#, [:]) }
        sheet.send()
        _ = await failure(sheet)
        stub.respond = { [server] in server!.answer($0) }
        sheet.tryAgain()
        let isReady = await reached(15) { sheet.canSend }
        XCTAssertTrue(isReady)
        XCTAssertEqual(stub.requests.count, 1)
        sheet.send()
        let isSent = await reached(15) { if case .sent = sheet.phase { true } else { false } }
        XCTAssertTrue(isSent)
        XCTAssertNotEqual(stub.requests[0].part("meta"), stub.requests[1].part("meta"))
    }

    /// Neither a 5xx nor the website's page says that the report got there, or that it did not. The sheet
    /// says both halves of that, the draft still waits, and the next press sends the same report under the
    /// same id, which the server knows again.
    func testAfterAnAnswerThatLeavesItOpenTheSameReportIsSentAgain() async throws {
        let stores: [@Sendable (ContractServer, StubReportServer.Request) -> StubReportServer.Answer] = [
            { server, request in _ = server.answer(request); return (503, #"{"error":"try again later"}"#, [:]) },
            { _, _ in (500, #"{"error":"something broke"}"#, [:]) },
            { _, _ in (200, "<!doctype html><title>Flight Deck</title>", [:]) },
        ]
        for (round, area) in ["tabs", "tasks", "phone"].enumerated() {
            let opened = try await open(area), id = try XCTUnwrap(opened.out.first), before = stub.requests.count
            let sheet = try await review()
            stub.respond = { [server] in stores[round](server!, $0) }
            sheet.send()
            let sentence = await failure(sheet)
            XCTAssertEqual(sentence, "The report server did not confirm the report. It may have arrived all the same, and trying again cannot send it twice.")
            let waiting = try await status(id)
            XCTAssertEqual(waiting, ["drafted"])
            stub.respond = { [server] in server!.answer($0) }
            let canTry = await reached { sheet.canTryAgain }
            XCTAssertTrue(canTry)
            let sentSoFar = stub.requests.count
            sheet.tryAgain()
            let isSent = await reached(15) { if case .sent = sheet.phase { true } else { false } }
            XCTAssertTrue(isSent, area)
            XCTAssertEqual(stub.requests.count, sentSoFar + 1)
            let these = stub.requests[before...]
            XCTAssertEqual(Set(these.map { $0.part("meta") }).count, 1, "one id, and one list of files")
            XCTAssertEqual(Set(these.map { $0.part("bundle") }).count, 1)
            XCTAssertEqual(server.stored.count, round + 1, "never twice")
            sheet.done()
        }
    }

    func testTooLarge() async throws {
        _ = try await open()
        let sheet = try await review()
        stub.respond = { _ in (413, #"{"error":"the report is over 2 MB"}"#, [:]) }
        sheet.send()
        let sentence = await failure(sheet)
        XCTAssertEqual(sentence, "the report is over 2 MB")
        desk.sheet = nil

        // Too large here already: it never leaves, and the sheet says what to take out.
        sizeLimit = 4_000
        let small = try await review()
        let refusal = await failure(small)
        XCTAssertTrue(refusal?.hasPrefix("This report is too big to send") == true, refusal ?? "none")
        XCTAssertFalse(small.canSend)
        XCTAssertEqual(stub.requests.count, 1)
    }

    /// A long conversation is cut to the 750 KB a request should have. With a huge plan as well, which is
    /// never cut, the request may have up to 2 MB. Either way it fits before anyone sees it.
    func testTheLargestReportsFitBeforeTheyAreShown() async throws {
        for (round, area) in ["tabs", "tasks"].enumerated() {
            try fixture.talk(1_100)
            if round == 1 { try fixture.plan(bytes: 1_450_000) }
            _ = try await open(area)
            let sheet = try await review()
            sheet.draft.includesTranscript = true
            let isReady = await reached(60) { sheet.canSend && sheet.files.contains { $0.name == "transcript.jsonl" } }
            XCTAssertTrue(isReady, "\(sheet.phase)")
            XCTAssertTrue(sheet.files.first { $0.name == "transcript.jsonl" }?.why.contains("Newest part only") == true)
            let shown = sheet.files
            sheet.send()
            let isSent = await reached(30) { if case .sent = sheet.phase { true } else { false } }
            XCTAssertTrue(isSent, "\(sheet.phase)")
            let bytes = try XCTUnwrap(stub.requests.last).body.count
            if round == 0 { XCTAssertTrue((500_000...750_000).contains(bytes), "\(bytes): no more than the target, and cut no more than it has to be") }
            else { XCTAssertTrue((750_001...2_000_000).contains(bytes), "\(bytes): the plan is whole") }
            let listed = (server.stored.last?.meta["files"] as? [[String: Any]] ?? []).map { "\($0["name"] ?? "") \($0["bytes"] ?? "")" }
            XCTAssertEqual(listed, shown.map { "\($0.name) \($0.bytes)" })
            sheet.done()
        }
    }

    /// One press is for one report: the next draft waits for its own.
    func testASecondDraftWaitsBehindTheFirst() async throws {
        let opened = [try await open("tasks"), try await open("phone")]
        let first = try XCTUnwrap(opened[0].out.first), second = try XCTUnwrap(opened[1].out.first)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(desk.waitingCount, 2)
        let sheet = try await review()
        XCTAssertEqual(sheet.record?.uuidString, first)
        XCTAssertNil(desk.waiting, "no second question over the first")
        sheet.send()
        let isSent = await reached(15) { if case .sent = sheet.phase { true } else { false } }
        XCTAssertTrue(isSent)
        sheet.done()
        XCTAssertNil(desk.sheet, "the second does not open by itself")
        XCTAssertEqual(desk.waiting?.id.uuidString, second)
        try await aWhile()
        let waiting = try await status(second)
        XCTAssertEqual(waiting, ["drafted"])
        XCTAssertEqual(server.stored.count, 1)

        let next = try await review()
        next.send()
        let isSentToo = await reached(15) { if case .sent = next.phase { true } else { false } }
        XCTAssertTrue(isSentToo)
        XCTAssertEqual(server.stored.map { $0.meta["area"] as? String }, ["tasks", "phone"])
        XCTAssertNotEqual(server.stored[0].reference, server.stored[1].reference)
    }
}

/// `services/bug-report/README.md` as a server: what the Worker refuses, this refuses.
final class ContractServer: @unchecked Sendable {
    struct Stored { var id: String; var meta: [String: Any]; var zip: Data; var reference: String }
    private let lock = NSLock()
    private var _stored: [Stored] = []
    var stored: [Stored] { lock.withLock { _stored } }

    func answer(_ request: StubReportServer.Request) -> StubReportServer.Answer {
        func refuse(_ status: Int, _ why: String) -> StubReportServer.Answer { (status, #"{"error":"\#(why)"}"#, [:]) }
        guard request.head.hasPrefix("POST /bug-report ") else { return refuse(405, "send reports with POST") }
        guard !request.head.lowercased().contains("\r\norigin:") else { return refuse(400, "reports come from the app, not a web page") }
        guard request.body.count <= StubReportServer.most else { return refuse(413, "the report is over 2 MB") }
        guard let metaAt = request.body.range(of: Data("name=\"meta\"".utf8)), let bundleAt = request.body.range(of: Data("name=\"bundle\"".utf8)),
              metaAt.lowerBound < bundleAt.lowerBound, let raw = request.part("meta"), let zip = request.part("bundle") else {
            return refuse(400, "two parts, meta first")
        }
        guard raw.count <= 64 * 1024 else { return refuse(413, "meta is over 64 KB") }
        guard let meta = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], meta["v"] as? Int == 1 else { return refuse(400, "meta must be JSON") }
        func matches(_ field: String, _ pattern: String) -> Bool {
            (meta[field] as? String)?.range(of: "^(?:\(pattern))$", options: [.regularExpression, .caseInsensitive]) != nil
        }
        let version = "[0-9a-z][0-9a-z.+_-]{0,31}"
        for (field, pattern) in [
            ("id", "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}"), ("sha256", "[0-9a-f]{64}"), ("kind", "bug|struggle"),
            ("area", "planning|tasks|tabs|phone|hosts|guided|other"), ("appVersion", version), ("build", version),
            ("macOS", #"(?:macOS |Version )?\d{1,3}(?:\.\d{1,3}){0,2}(?: \((?:Build )?[0-9a-z]{1,12}\))?"#),
        ] where !matches(field, pattern) { return refuse(400, "meta.\(field) is wrong") }
        for (field, limit) in [("title", 200), ("description", 5000)] {
            guard let text = meta[field] as? String, text.count <= limit else { return refuse(400, "meta.\(field) is wrong") }
        }
        guard (meta["title"] as? String)?.allSatisfy(\.isWhitespace) == false else { return refuse(400, "meta.title must be filled in") }
        guard meta["contact"] is NSNull || (meta["contact"] as? String).map({ $0.count <= 200 }) == true else { return refuse(400, "meta.contact is wrong") }
        guard let files = meta["files"] as? [[String: Any]],
              files.allSatisfy({ ($0["name"] as? String).map { !$0.isEmpty && $0.count <= 512 } == true && ($0["bytes"] as? Int).map { $0 >= 0 } == true }) else {
            return refuse(400, "meta.files is wrong")
        }
        guard zip.starts(with: Data("PK\u{3}\u{4}".utf8)) else { return refuse(400, "not a zip") }
        let sha = SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined(), id = (meta["id"] as? String ?? "").lowercased()
        guard sha == (meta["sha256"] as? String)?.lowercased() else { return refuse(400, "meta.sha256 is not the bundle's") }

        return lock.withLock {
            func stored(_ status: Int, _ report: Stored) -> StubReportServer.Answer {
                (status, #"{"id":"\#(meta["id"] as? String ?? "")","reference":"\#(report.reference)","expires":"2027-03-15"}"#, ["Cache-Control": "no-store"])
            }
            if let held = _stored.first(where: { $0.id == id }) {
                return held.meta["sha256"] as? String == sha ? stored(200, held) : refuse(409, "this id is stored with another sha256")
            }
            // Eight characters, as the Worker's are.
            let reference = "FD-" + String(SHA256.hash(data: Data(id.utf8)).map { "ABCDEFGHJKMNPQRSTUVWXYZ23456789".map { $0 }[Int($0) % 31] }.prefix(8))
            let report = Stored(id: id, meta: meta, zip: zip, reference: reference)
            _stored.append(report)
            return stored(201, report)
        }
    }
}
