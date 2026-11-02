import XCTest
@testable import FleetKit

/// `client.lostMessage`: the phone telling the Mac one of its messages vanished.
final class LostMessageWireTests: XCTestCase {
    private func report() -> LostMessageReport {
        LostMessageReport(
            messageToken: UUID(), session: UUID(), stage: "neverApplied", failureReason: nil,
            textLength: 7, textPreview: "ship it",
            sentAt: Date(timeIntervalSince1970: 1_000_000),
            acceptedAt: Date(timeIntervalSince1970: 1_000_001),
            deliveredAt: Date(timeIntervalSince1970: 1_000_010), failedAt: nil,
            detectedAt: Date(timeIntervalSince1970: 1_000_100),
            activity: "idle", waitingFor: nil, connection: "connected", appBuild: "1.2 (34)"
        )
    }

    func testTheCommandRoundTrips() throws {
        let command = FleetCommand.reportLostMessage(token: UUID(), report: report())
        let data = try JSONEncoder().encode(command)
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: data), command)
    }

    func testTheOpIsClientLostMessage() throws {
        let data = try JSONEncoder().encode(FleetCommand.reportLostMessage(token: UUID(), report: report()))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["op"] as? String, "client.lostMessage")
        XCTAssertNotNil(object["token"])
        XCTAssertNotNil(object["report"] as? [String: Any])
    }

    func testTheCommandTravelsInsideACmdFrame() throws {
        let command = FleetCommand.reportLostMessage(token: UUID(), report: report())
        let frame = ClientFrame.cmd(cid: 4, command)
        let data = try JSONEncoder().encode(frame)
        XCTAssertEqual(try JSONDecoder().decode(ClientFrame.self, from: data), frame)
    }

    func testTimestampsAreReadableISO8601AndOptionalFieldsAreAbsent() throws {
        let data = try JSONEncoder().encode(report())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["sentAt"] as? String, "1970-01-12T13:46:40.000Z")
        XCTAssertNil(object["failedAt"])
        XCTAssertNil(object["failureReason"])
    }

    func testAReportMissingARequiredFieldIsRefused() throws {
        let data = try JSONEncoder().encode(report())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "messageToken")
        let broken = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try JSONDecoder().decode(LostMessageReport.self, from: broken))
    }
}

/// The phone's bounded queue of reports the Mac has not yet acked.
final class LostMessageQueueTests: XCTestCase {
    private func report(_ n: Int = 0) -> LostMessageReport {
        LostMessageReport(
            messageToken: UUID(), session: UUID(), stage: "noAck", failureReason: nil,
            textLength: n, textPreview: "", sentAt: Date(timeIntervalSince1970: 0),
            acceptedAt: nil, deliveredAt: nil, failedAt: nil,
            detectedAt: Date(timeIntervalSince1970: 1), activity: nil, waitingFor: nil,
            connection: "connected", appBuild: "1"
        )
    }

    func testAnEnqueuedReportKeepsItsTokenUntilAcked() {
        var queue = LostMessageQueue()
        let token = queue.enqueue(report())
        XCTAssertEqual(queue.unsent.map(\.token), [token])
        XCTAssertEqual(queue.unsent.map(\.token), [token], "reading does not consume")
        queue.acknowledge(token)
        XCTAssertTrue(queue.unsent.isEmpty)
    }

    func testEachReportGetsAFreshToken() {
        var queue = LostMessageQueue()
        XCTAssertNotEqual(queue.enqueue(report()), queue.enqueue(report()))
    }

    func testTheQueueIsCappedAtFiftyAndDropsTheOldest() {
        var queue = LostMessageQueue()
        for n in 0..<60 { queue.enqueue(report(n)) }
        XCTAssertEqual(queue.unsent.count, 50)
        XCTAssertEqual(queue.unsent.first?.report.textLength, 10)
        XCTAssertEqual(queue.unsent.last?.report.textLength, 59)
    }
}
