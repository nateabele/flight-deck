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

    private func bundle(_ contents: Data = Data("PK\u{3}\u{4}zip".utf8)) throws -> BugReportBundle {
        let home = folder.appendingPathComponent(UUID().uuidString), files = home.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: files.appendingPathComponent("report.json"))
        let zip = home.appendingPathComponent("bundle.zip")
        try contents.write(to: zip)
        return BugReportBundle(directory: files, files: [.init(name: "report.json", bytes: 2, why: "w")], zip: zip,
                               sha256: SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined())
    }
    private func sender() -> BugReportSender {
        BugReportSender(endpoint: stub.url, redactor: BugReportRedactor(BugReportRedactorTests.identity))
    }
    private var draft: BugReportDraft {
        BugReportDraft(kind: .struggle, area: .phone, title: "It stopped", description: "at /Users/quillon/x.md", contact: "me@example.com")
    }
    private let stored = #"{"id":"x","reference":"FD-ABC123","expires":"2027-03-15"}"#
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
        XCTAssertTrue(request.partHead("bundle")?.contains("Content-Type: application/zip") == true)
        let meta = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(request.part("meta"))) as? [String: Any])
        XCTAssertEqual(meta["v"] as? Int, 1)
        XCTAssertEqual(meta["id"] as? String, draft.id.uuidString.lowercased())
        XCTAssertEqual(meta["kind"] as? String, "struggle")
        XCTAssertEqual(meta["area"] as? String, "phone")
        XCTAssertEqual(meta["title"] as? String, "It stopped")
        XCTAssertEqual(meta["description"] as? String, "at ~/<path>.md")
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
        for status in [400, 409, 413, 429] {
            stub.reset([(status, #"{"error":"Too many reports. Try again in an hour."}"#, ["Retry-After": "3600"])])
            let kept = try bundle()
            let error = await error(kept)
            XCTAssertEqual(error, .refused("Too many reports. Try again in an hour."), "\(status)")
            XCTAssertEqual(stub.requests.count, 1, "\(status)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.zip.path), "a report that was not stored is kept")
        }
    }

    func testAServerThatKeepsFailingSaysSoAndOneThatIsGoneIsOffline() async throws {
        stub.answers = Array(repeating: (500, "<html>oops</html>", [:]), count: 3)
        let failing = await error(try bundle())
        XCTAssertEqual(failing, .refused("The report server answered with an error (500). Try again later."))
        stub.stop()
        let gone = await error(try bundle())
        XCTAssertEqual(gone, .offline)
    }

    func testARedirectIsNotFollowed() async throws {
        stub.answers = [(307, "{}", ["Location": stub.url.absoluteString + "/elsewhere"])]
        let error = await error(try bundle())
        XCTAssertEqual(error, .refused("The report server answered with an error (307). Try again later."))
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testAChangedOrOversizedZipIsNeverSent() async throws {
        let changed = try bundle()
        try Data("other".utf8).write(to: changed.zip)
        let error = await error(changed)
        XCTAssertEqual(error, .refused("The report's files changed after they were collected. Collect them again."))
        let large = await self.error(try bundle(Data(count: 25_000_001)))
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
        var draft = draft
        draft.title = String(repeating: "t", count: 200)
        draft.description = String(repeating: "界", count: 4990) + "\"the end\""
        _ = try await sender().send(try bundle(), for: draft)
        let (bytes, meta) = try sentMeta()
        XCTAssertLessThanOrEqual(bytes, 64 * 1024)
        XCTAssertEqual(meta["description"] as? String, draft.description)
        XCTAssertEqual(meta["title"] as? String, draft.title)
    }

    func testWordsThatAreTooLongAreRefusedHereAndNeverCut() async throws {
        var long = draft
        long.description = String(repeating: "word ", count: 1001)
        let error = await error(try bundle(), long)
        XCTAssertEqual(error, .refused("The description is 5005 characters long, and 5000 is the most that can be sent. Shorten it and send again."))
        XCTAssertEqual(stub.requests.count, 0)
    }

    func testTheFileListGivesWayBeforeThePersonsWordsAndSaysSo() async throws {
        stub.answers = [(201, stored, [:])]
        var bundle = try bundle(), draft = draft
        bundle.files = (0..<2000).map { .init(name: "a-file-with-quite-a-long-name-\($0).json", bytes: 10, why: "w") }
        draft.description = String(repeating: "界", count: 5000)
        _ = try await sender().send(bundle, for: draft)
        let (bytes, meta) = try sentMeta()
        XCTAssertLessThanOrEqual(bytes, 64 * 1024)
        XCTAssertEqual(meta["description"] as? String, draft.description)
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
    private let listener: NWListener
    private let queue = DispatchQueue(label: "stub-report-server")
    private let lock = NSLock()
    private var _requests: [Request] = [], _answers: [Answer?] = []
    var requests: [Request] { lock.withLock { _requests } }
    var answers: [Answer?] { get { lock.withLock { _answers } } set { lock.withLock { _answers = newValue } } }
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
        let answer: Answer? = lock.withLock { _requests.append(request); return _answers.isEmpty ? nil : _answers.removeFirst() }
        guard let answer else { return connection.cancel() }
        var text = "HTTP/1.1 \(answer.status) X\r\nContent-Length: \(answer.body.utf8.count)\r\nConnection: close\r\n"
        for (key, value) in answer.headers { text += "\(key): \(value)\r\n" }
        connection.send(content: Data((text + "\r\n" + answer.body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
