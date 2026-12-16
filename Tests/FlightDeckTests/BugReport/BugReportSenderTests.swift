import CryptoKit
import Network
import XCTest
@testable import FlightDeck

/// Every case talks to a stub on 127.0.0.1. Nothing here may name the real endpoint.
final class BugReportSenderTests: XCTestCase {
    private var stub: StubReportServer!
    private var folder: URL!

    override func setUp() async throws {
        stub = try await StubReportServer.start()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("bug-report-send-\(UUID().uuidString)")
    }
    override func tearDown() async throws { stub.stop(); try? FileManager.default.removeItem(at: folder) }

    private func bundle(_ contents: Data = Data("PK\u{3}\u{4}zip".utf8), title: String = "It stopped", description: String = "at ~/….md") throws -> BugReportBundle {
        let home = folder.appendingPathComponent(UUID().uuidString), files = home.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: files.appendingPathComponent("report.json"))
        let zip = home.appendingPathComponent("bundle.zip")
        try contents.write(to: zip)
        return BugReportBundle(title: title, description: description, directory: files, files: [.init(name: "report.json", bytes: 2, why: "w")], zip: zip,
                               sha256: SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined())
    }
    private func sender() -> BugReportSender {
        BugReportSender(endpoint: stub.url)
    }
    private var draft: BugReportDraft {
        BugReportDraft(id: id, kind: .struggle, area: .phone, title: "the draft's own, never sent", description: "at /Users/quillon/x.md", contact: "me@example.com")
    }
    private let id = UUID()
    private var stored: String { #"{"id":"\#(id.uuidString.lowercased())","reference":"FD-ABC123","expires":"2027-03-15"}"# }
    private func error(_ bundle: BugReportBundle, _ draft: BugReportDraft? = nil) async -> BugReportError? {
        do { _ = try await sender().send(bundle, for: draft ?? self.draft); return nil } catch { return error as? BugReportError }
    }

    func testItSendsTheContractsTwoPartsAndDeletesTheFiles() async throws {
        stub.answers = [(201, stored, [:])]
        let zip = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let bundle = try bundle(zip), draft = draft
        let receipt = try await sender().send(bundle, for: draft)
        XCTAssertEqual(receipt.reference, "FD-ABC123")
        // The day itself, wherever this runs.
        XCTAssertEqual(receipt.expires.map { Calendar.current.dateComponents([.year, .month, .day], from: $0) }, DateComponents(year: 2027, month: 3, day: 15))
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertTrue(request.head.hasPrefix("POST /bug-report "))
        XCTAssertTrue(request.head.lowercased().contains("content-type: multipart/form-data; boundary="))
        XCTAssertEqual(request.part("bundle"), zip)
        // Without its length the Worker spends several times the time it has on reading it.
        XCTAssertTrue(request.head.lowercased().contains("\r\ncontent-length: \(request.body.count)\r\n"), request.head)
        XCTAssertFalse(request.head.lowercased().contains("transfer-encoding"), request.head)
        XCTAssertTrue(request.partHead("bundle")?.contains("Content-Type: application/zip") == true)
        let meta = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(request.part("meta"))) as? [String: Any])
        XCTAssertEqual(meta["v"] as? Int, 1)
        XCTAssertEqual(meta["id"] as? String, draft.id.uuidString.lowercased())
        XCTAssertEqual(meta["kind"] as? String, "struggle")
        XCTAssertEqual(meta["area"] as? String, "phone")
        XCTAssertEqual(meta["title"] as? String, "It stopped")
        XCTAssertEqual(meta["description"] as? String, "at ~/….md")
        XCTAssertEqual(meta["contact"] as? String, "me@example.com")
        XCTAssertEqual(meta["sha256"] as? String, bundle.sha256)
        XCTAssertEqual((meta["files"] as? [[String: Any]])?.first?["bytes"] as? Int, 2)
        for key in ["appVersion", "build", "macOS"] {
            XCTAssertNotNil((meta[key] as? String)?.range(of: #"^[0-9][0-9A-Za-z.-]*$"#, options: .regularExpression), "\(key): \(meta[key] ?? "none")")
        }
        // The server refuses a bad report, and knows a retry, before it stores anything.
        let order = ["meta", "bundle"].compactMap { request.body.range(of: Data("name=\"\($0)\"".utf8))?.lowerBound }
        XCTAssertEqual(order.count, 2)
        XCTAssertLessThan(order[0], order[1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.zip.deletingLastPathComponent().path))
    }

    func testNoContactIsSentAsNull() async throws {
        stub.answers = [(200, stored, [:])]
        var draft = draft; draft.contact = nil
        _ = try await sender().send(try bundle(), for: draft)
        let meta = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(stub.requests.first?.part("meta"))) as? [String: Any])
        XCTAssertTrue(meta["contact"] is NSNull)
    }

    func testAServerErrorAndADroppedConnectionAreRetriedWithTheSameReport() async throws {
        stub.answers = [(503, #"{"error":"later"}"#, [:]), nil, (200, stored, [:])]
        let receipt = try await sender().send(try bundle(), for: draft)
        XCTAssertEqual(receipt.reference, "FD-ABC123")
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertEqual(Set(stub.requests.map { $0.part("meta") }).count, 1)
    }

    func testARefusalIsNotRetriedAndItsWordsAreTheServers() async throws {
        for status in [400, 413, 429] {
            stub.reset([(status, #"{"error":"Too many reports. Try again in an hour."}"#, ["Retry-After": "3600"])])
            let kept = try bundle()
            let error = await error(kept)
            XCTAssertEqual(error, .refused("Too many reports. Try again in an hour."), "\(status)")
            XCTAssertEqual(stub.requests.count, 1, "\(status)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.zip.path), "a report that was not stored is kept")
        }
    }

    /// Either 409 is final for this id: it is taken with other files, or it cannot be used at all.
    func testAnIdTheServerWillNotTakeIsNotRetried() async throws {
        for message in ["this id is stored with another sha256", "this id cannot be used; send the report with a new one"] {
            stub.reset([(409, #"{"error":"\#(message)"}"#, [:])])
            let error = await error(try bundle())
            XCTAssertEqual(error, .idUnusable)
            XCTAssertEqual(stub.requests.count, 1)
        }
    }

    /// Three minutes in the app. The server here takes the report and never answers.
    func testOnePressEndsWithinItsLimitAndNothingFollows() async throws {
        XCTAssertEqual(BugReportSender.limit, 180)
        stub.answers = Array(repeating: StubReportServer.silence, count: 3)
        var sender = sender()
        sender.limit = 0.5
        let kept = try bundle(), draft = draft, start = Date()
        do { _ = try await sender.send(kept, for: draft); XCTFail("sent") } catch {
            XCTAssertEqual(error as? BugReportError, .refused("The report server did not answer in time, so Flight Deck stopped. The report may already have arrived."))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.zip.path))
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testCancelEndsAnUploadThatIsUnderWay() async throws {
        stub.answers = [StubReportServer.silence]
        let sender = sender(), kept = try bundle(), draft = draft
        let sending = Task { try await sender.send(kept, for: draft) }
        while stub.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let start = Date()
        sending.cancel()
        let result = await sending.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.zip.path), "it can be sent again, or copied")
    }

    func testAVersionIsOneWordOfAtMost32() {
        XCTAssertEqual(BugReportSender.plain("0.3.4+abc_1 (dev) build"), "0.3.4+abc_1devbuild")
        XCTAssertEqual(BugReportSender.plain("1." + String(repeating: "9", count: 40)).count, 32)
        XCTAssertEqual(BugReportSender.plain("unknown"), "0")
    }

    func testAServerThatKeepsFailingSaysSoAndOneThatIsGoneIsOffline() async throws {
        stub.answers = Array(repeating: (500, "<html>oops</html>", [:]), count: 3)
        let failing = await error(try bundle())
        XCTAssertEqual(failing, .uncertain)
        stub.stop()
        let gone = await error(try bundle())
        XCTAssertEqual(gone, .offline)
    }

    /// With the day's allowance used up, the website behind the Worker's route answers in its place, and
    /// says 200 to everything. Only the contract's own JSON, about this report, means that it is stored, and
    /// any other answer leaves it open: the same report may have got there a moment before.
    func testAnAnswerThatIsNotTheContractsIsNotAReceipt() async throws {
        let id = id.uuidString.lowercased()
        for body in ["<!doctype html><title>Flight Deck</title>", "", "{}", "[]", #"{"ok":true}"#, #"{"error":"no"}"#, #"{"reference":"FD-ABCD2345"}"#,
                     #"{"id":"\#(id)","reference":""}"#, #"{"id":"\#(id)","reference":"<b>"}"#, #"{"id":"\#(UUID().uuidString)","reference":"FD-ABCD2345"}"#] {
            for status in [200, 201] {
                stub.reset([(status, body, [:])])
                let kept = try bundle(), error = await error(kept)
                XCTAssertEqual(error, .uncertain, "\(status) \(body)")
                XCTAssertEqual(stub.requests.count, 1, "the person decides about another")
                XCTAssertTrue(FileManager.default.fileExists(atPath: kept.zip.path), "kept for Try again: \(body)")
            }
        }
        for status in [400, 404, 409, 413, 429] as [Int] {
            stub.reset([(status, "<html>no</html>", [:])])
            let error = await error(try bundle())
            XCTAssertEqual(error, .uncertain, "\(status)")
        }
    }

    /// A 5xx does not say whether the report got there, whatever its words, and nor does what comes after it.
    func testAServerErrorLeavesItOpen() async throws {
        let later: StubReportServer.Answer = (503, #"{"error":"try again later"}"#, ["Retry-After": "5"])
        for answers in [[later, later, later], [later, nil, nil], [later, (200, "<html>", [:])]] as [[StubReportServer.Answer?]] {
            stub.reset(answers)
            let kept = try bundle(), error = await error(kept)
            XCTAssertEqual(error, .uncertain)
            XCTAssertEqual(stub.requests.count, answers.count)
            XCTAssertEqual(Set(stub.requests.map(\.body.count)).count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.zip.path))
        }
    }

    func testARedirectIsNotFollowed() async throws {
        stub.answers = [(307, "{}", ["Location": stub.url.absoluteString + "/elsewhere"])]
        let error = await error(try bundle())
        XCTAssertEqual(error, .uncertain)
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testAChangedOrOversizedZipIsNeverSent() async throws {
        let changed = try bundle()
        try Data("other".utf8).write(to: changed.zip)
        let error = await error(changed)
        XCTAssertEqual(error, .refused("The report's files changed after they were collected. Collect them again."))
        XCTAssertEqual(BugReportSender.maxRequestBytes, 2_000_000, "all the server takes, in all")
        let large = await self.error(try bundle(Data(count: 2_000_000)))
        guard case .tooLarge = large else { return XCTFail("\(String(describing: large))") }
        XCTAssertEqual(stub.requests.count, 0)
    }

    /// The maintainer's rule: it always asks before submitting. A failed report is sent again only by
    /// the person pressing Send again, so nothing may arrive once `send` has returned.
    func testNothingIsSentAfterSendReturnsOrIsCancelled() async throws {
        stub.answers = Array(repeating: (503, "{}", [:]), count: 3)
        _ = await error(try bundle())
        XCTAssertEqual(stub.requests.count, 3)
        stub.answers = Array(repeating: (201, stored, [:]), count: 9)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(stub.requests.count, 3)

        stub.reset(Array(repeating: (503, "{}", [:]), count: 3))
        var slow = sender()
        slow.pause = { _ in try? await Task.sleep(for: .seconds(30)) }
        let report = try bundle(), draft = draft
        let sending = Task { [slow] in try await slow.send(report, for: draft) }
        while stub.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        sending.cancel()
        _ = await sending.result
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(stub.requests.count, 1)
    }

    private func sentMeta() throws -> (bytes: Int, meta: [String: Any]) {
        let data = try XCTUnwrap(stub.requests.last?.part("meta"))
        return (data.count, try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any]))
    }

    /// The end of a description is where people say what happened, so it arrives whole.
    func testTheLongestDescriptionAllowedArrivesWhole() async throws {
        stub.answers = [(201, stored, [:])]
        let title = String(repeating: "t", count: 200), description = String(repeating: "界", count: 4990) + "\"the end\""
        _ = try await sender().send(try bundle(title: title, description: description), for: draft)
        let (bytes, meta) = try sentMeta()
        XCTAssertLessThanOrEqual(bytes, 64 * 1024)
        XCTAssertEqual(meta["description"] as? String, description)
        XCTAssertEqual(meta["title"] as? String, title)
    }

    func testWordsThatAreTooLongAreRefusedHereAndNeverCut() async throws {
        let error = await error(try bundle(description: String(repeating: "word ", count: 1001)))
        XCTAssertEqual(error, .refused("The description is 5005 characters long, and 5000 is the most that can be sent. Shorten it and send again."))
        let untitled = await self.error(try bundle(title: " "))
        XCTAssertEqual(untitled, .refused("The report has no title. Collect it again."))
        XCTAssertEqual(stub.requests.count, 0)
    }

    func testTheFileListGivesWayBeforeThePersonsWordsAndSaysSo() async throws {
        stub.answers = [(201, stored, [:])]
        var bundle = try bundle(description: String(repeating: "界", count: 5000))
        bundle.files = (0..<2000).map { .init(name: "a-file-with-quite-a-long-name-\($0).json", bytes: 10, why: "w") }
        _ = try await sender().send(bundle, for: draft)
        let (bytes, meta) = try sentMeta()
        XCTAssertLessThanOrEqual(bytes, 64 * 1024)
        XCTAssertEqual(meta["description"] as? String, bundle.description)
        let files = try XCTUnwrap(meta["files"] as? [[String: Any]])
        XCTAssertEqual(files.last?["name"] as? String, "\(2000 - (files.count - 1)) more files, listed in report.json")
        XCTAssertEqual(files.compactMap { $0["bytes"] as? Int }.reduce(0, +), 20_000)
    }

    func testAReferenceOfAnyLengthIsShownAsItCame() async throws {
        stub.answers = [(201, stored.replacingOccurrences(of: "FD-ABC123", with: "FD-ABCD2345"), [:])]
        let receipt = try await sender().send(try bundle(), for: draft)
        XCTAssertEqual(receipt.reference, "FD-ABCD2345")
    }

    func testTheRealEndpointIsHTTPS() { XCTAssertEqual(BugReportSender.endpoint.scheme, "https") }
}

/// One HTTP request per connection, answered from a list; a nil answer drops the connection.
final class StubReportServer: @unchecked Sendable {
    struct Request {
        var head: String, body: Data
        private func piece(_ name: String) -> (head: String, body: Data)? {
            guard let boundary = head.components(separatedBy: "boundary=").dropFirst().first?.components(separatedBy: "\r\n").first?.trimmingCharacters(in: ["\""]),
                  let start = body.range(of: Data("name=\"\(name)\"".utf8)),
                  let gap = body.range(of: Data("\r\n\r\n".utf8), in: start.upperBound..<body.endIndex),
                  let end = body.range(of: Data("\r\n--\(boundary)".utf8), in: gap.upperBound..<body.endIndex) else { return nil }
            return (String(decoding: body[start.lowerBound..<gap.lowerBound], as: UTF8.self), Data(body[gap.upperBound..<end.lowerBound]))
        }
        func part(_ name: String) -> Data? { piece(name)?.body }
        func partHead(_ name: String) -> String? { piece(name)?.head }
    }
    typealias Answer = (status: Int, body: String, headers: [String: String])
    /// The most one request may hold, in all (`services/bug-report/README.md`).
    static let most = 2_000_000
    /// Takes the request and says nothing.
    static let silence: Answer = (0, "", [:])
    private let listener: NWListener
    private let queue = DispatchQueue(label: "stub-report-server")
    private let lock = NSLock()
    private var _requests: [Request] = [], _answers: [Answer?] = []
    var requests: [Request] { lock.withLock { _requests } }
    var answers: [Answer?] { get { lock.withLock { _answers } } set { lock.withLock { _answers = newValue } } }
    /// Decides each answer instead of the list, when there is one.
    var respond: (@Sendable (Request) -> Answer?)? { get { lock.withLock { _respond } } set { lock.withLock { _respond = newValue } } }
    private var _respond: (@Sendable (Request) -> Answer?)?
    private var silent: [NWConnection] = []
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/bug-report")! }
    func reset(_ answers: [Answer?]) { lock.withLock { _requests = []; _answers = answers } }
    func stop() { listener.cancel() }

    static func start() async throws -> StubReportServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = StubReportServer(try NWListener(using: parameters))
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            server.listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            server.listener.newConnectionHandler = { $0.start(queue: server.queue); server.read($0, Data()) }
            server.listener.start(queue: server.queue)
        }
        return server
    }
    private init(_ listener: NWListener) { self.listener = listener }

    private func read(_ connection: NWConnection, _ sofar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, done, error in
            let all = sofar + (data ?? Data())
            if let gap = all.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: all[..<gap.lowerBound], as: UTF8.self)
                let length = head.lowercased().components(separatedBy: "content-length: ").dropFirst().first
                    .flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                if all.count - gap.upperBound >= length { return answer(connection, Request(head: head, body: Data(all[gap.upperBound...]))) }
            }
            if done || error != nil { connection.cancel() } else { read(connection, all) }
        }
    }
    private func answer(_ connection: NWConnection, _ request: Request) {
        let respond = respond
        let listed: Answer? = lock.withLock { _requests.append(request); return respond != nil || _answers.isEmpty ? nil : _answers.removeFirst() }
        // Cloudflare's own limit for the plan, ahead of whatever the Worker would say.
        let refused: Answer? = request.body.count > Self.most ? (413, #"{"error":"the report is over 2 MB"}"#, [:]) : nil
        guard let answer = refused ?? respond.map({ $0(request) }) ?? listed else { return connection.cancel() }
        guard answer.status != 0 else { return lock.withLock { silent.append(connection) } }
        var text = "HTTP/1.1 \(answer.status) X\r\nContent-Length: \(answer.body.utf8.count)\r\nConnection: close\r\n"
        for (key, value) in answer.headers { text += "\(key): \(value)\r\n" }
        connection.send(content: Data((text + "\r\n" + answer.body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
