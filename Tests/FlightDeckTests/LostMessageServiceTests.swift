import FleetKit
import Network
import XCTest
@testable import FlightDeck

/// The Mac's side of `client.lostMessage`: the log, the dispatch, and the socket arm that
/// reaches them.
@MainActor
final class LostMessageServiceTests: XCTestCase {
    private final class Calls {
        var launched: [String] = []
        var delivered: [(prompt: String, tab: UUID)] = []
        var launchResult: UUID? = UUID()
        var deliverResult = true
    }

    private var dir: URL!
    private var logURL: URL { dir.appendingPathComponent("lost-messages.jsonl") }
    private let calls = Calls()

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func service(projects: [LostMessageDispatchPolicy.Project]) -> LostMessageService {
        let calls = self.calls
        return LostMessageService(
            log: LostMessageLog(fileURL: logURL),
            seams: .init(
                projects: { projects },
                launch: { path in calls.launched.append(path); return calls.launchResult },
                deliver: { prompt, tab in calls.delivered.append((prompt, tab)); return calls.deliverResult }),
            now: { Date(timeIntervalSince1970: 3_000_000) })
    }

    private let deck = LostMessageDispatchPolicy.Project(id: UUID(), path: "/p/flight-deck", remotes: [])

    private func report(stage: String = "neverApplied") -> LostMessageReport {
        LostMessageReport(
            messageToken: UUID(), session: UUID(), stage: stage, failureReason: nil, textLength: 3,
            textPreview: "yes", sentAt: Date(timeIntervalSince1970: 2_999_000), acceptedAt: nil,
            deliveredAt: nil, failedAt: nil, detectedAt: Date(timeIntervalSince1970: 2_999_100),
            activity: "idle", waitingFor: nil, connection: "connected", appBuild: "1 (1)")
    }

    private func logRecords() throws -> [LostMessageLogRecord] {
        let text = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try text.split(separator: "\n").map { try decoder.decode(LostMessageLogRecord.self, from: Data($0.utf8)) }
    }

    func testAReportWithAFlightDeckProjectOpensATabAndTypesThePrompt() async throws {
        let sut = service(projects: [deck])
        let r = report()
        let token = UUID()
        await sut.handle(token: token, report: r)?.value

        XCTAssertEqual(calls.launched, ["/p/flight-deck"])
        XCTAssertEqual(calls.delivered.map(\.prompt), [LostMessageDispatchPolicy.prompt(for: r)])
        let records = try logRecords()
        XCTAssertEqual(records.map(\.outcome), ["dispatched"])
        XCTAssertEqual(records.first?.token, token)
        XCTAssertEqual(records.first?.report, r)
        XCTAssertEqual(records.first?.agentSession, calls.delivered.first?.tab)
    }

    func testAReportWithNoFlightDeckProjectIsLoggedAndLaunchesNothing() async throws {
        let sut = service(projects: [.init(id: UUID(), path: "/p/website", remotes: [])])
        await sut.handle(token: UUID(), report: report())?.value
        XCTAssertTrue(calls.launched.isEmpty)
        XCTAssertEqual(try logRecords().map(\.outcome), ["no-project"])
    }

    func testASuppressedReportIsStillLogged() async throws {
        let sut = service(projects: [deck])
        let r = report()
        await sut.handle(token: UUID(), report: r)?.value
        let second = sut.handle(token: UUID(), report: r)
        XCTAssertNil(second, "same session and stage inside the cooldown launches nothing")
        XCTAssertEqual(calls.launched.count, 1)
        let records = try logRecords()
        XCTAssertEqual(records.map(\.outcome), ["dispatched", "suppressed"])
        XCTAssertNotNil(records.last?.detail)
    }

    func testAResentTokenIsNeitherDispatchedNorLoggedTwice() async throws {
        let sut = service(projects: [deck])
        let token = UUID(), r = report()
        await sut.handle(token: token, report: r)?.value
        XCTAssertNil(sut.handle(token: token, report: r))
        XCTAssertEqual(try logRecords().count, 1)
        XCTAssertEqual(calls.launched.count, 1)
    }

    func testAFailedLaunchIsLoggedAsFailed() async throws {
        calls.launchResult = nil
        let sut = service(projects: [deck])
        await sut.handle(token: UUID(), report: report())?.value
        XCTAssertTrue(calls.delivered.isEmpty)
        XCTAssertEqual(try logRecords().map(\.outcome), ["dispatch-failed"])
    }

    func testAPromptTheTabNeverTookIsLoggedAsFailed() async throws {
        calls.deliverResult = false
        let sut = service(projects: [deck])
        await sut.handle(token: UUID(), report: report())?.value
        XCTAssertEqual(try logRecords().map(\.outcome), ["dispatch-failed"])
    }

    // MARK: over the socket

    /// The only test that would catch `client.lostMessage` wired to the wrong arm of `apply`,
    /// or a missing ack: the phone resends a report it never saw acked.
    func testTheCommandIsAckedAndReachesTheService() async throws {
        let harness = FleetTestHarness()
        defer { harness.service.stop() }
        harness.service.lostMessages = service(projects: [deck])
        let port = try await harness.start()

        let client = FleetClient(key: harness.key)
        let token = UUID(), r = report()
        let acked = expectation(description: "ack")
        client.onFrame = { frame in
            if case .ack = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        let attached = expectation(description: "attached")
        let observer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if !harness.service.attachedSlots.isEmpty { attached.fulfill() }
            }
        }
        await fulfillment(of: [attached], timeout: 10)
        observer.invalidate()
        client.send(.reportLostMessage(token: token, report: r))
        await fulfillment(of: [acked], timeout: 10)
        client.disconnect()

        // The dispatch runs in a task behind the ack; the log line is what proves it ran.
        let deadline = Date().addingTimeInterval(5)
        while ((try? logRecords().count) ?? 0) == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(try logRecords().map(\.token), [token])
    }
}
