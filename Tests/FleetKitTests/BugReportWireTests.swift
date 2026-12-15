import XCTest
@testable import FleetKit

/// `bugReport.open` and `bugReport.status`: the exact keys on the wire, and the contract's limits.
final class BugReportWireTests: XCTestCase {
    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    func testTheRequestsAndReplyRoundTrip() throws {
        let id = UUID(), tab = UUID()
        let open = FleetRequest.bugReportOpen(WireBugReportDraft(
            kind: "bug", area: "tabs", title: "t", description: "d", session: tab, intake: "i"))
        XCTAssertEqual(try object(open)["op"] as? String, "bugReport.open")
        let status = FleetRequest.bugReportStatus(id: id)
        XCTAssertEqual(try object(status)["op"] as? String, "bugReport.status")
        XCTAssertEqual(try object(status)["id"] as? String, id.uuidString)
        for request in [open, status] {
            XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)
        }
        let frame = ServerFrame.bugReport(cid: 7, WireBugReport(id: id, state: WireBugReport.sent, reference: "FD-ABC123"))
        XCTAssertEqual(try object(frame)["t"] as? String, "bugReport")
        XCTAssertEqual(frame.correlationID, 7)
        XCTAssertFalse(frame.continuesStream)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
    }

    /// A value from the future is answered, not a dropped socket.
    func testAnUnknownKindStillDecodes() throws {
        let text = #"{"op":"bugReport.open","report":{"kind":"praise","area":"moon","title":"t","description":"d"}}"#
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: Data(text.utf8)),
                       .bugReportOpen(WireBugReportDraft(kind: "praise", area: "moon", title: "t", description: "d")))
    }

    /// No agent may send a report: the wire has nothing to ask it with.
    func testTheOnlyOpsAreOpenAndStatus() {
        XCTAssertEqual(FleetRequest.opNames.filter { $0.lowercased().contains("report") }.sorted(),
                       ["bugReport.open", "bugReport.status"])
    }

    func testTheLimitsAreTheContractsAndTheSentenceNamesTheNumbers() {
        func text(_ count: Int) -> String { String(repeating: "a", count: count) }
        XCTAssertNil(BugReportLimits.problem(title: text(200), description: text(5_000), contact: text(200)))
        XCTAssertEqual(BugReportLimits.problem(title: text(201), description: "d"),
                       "The title is 201 characters long. The limit is 200.")
        XCTAssertEqual(BugReportLimits.problem(title: "t", description: text(5_001)),
                       "The description is 5001 characters long. The limit is 5000.")
        XCTAssertEqual(BugReportLimits.problem(title: "t", description: "d", contact: text(201)),
                       "The email is 201 characters long. The limit is 200.")
        XCTAssertEqual(BugReportLimits.problem(title: " \n", description: "d"), "The title is empty.")
        XCTAssertEqual(BugReportLimits.problem(title: "t", description: ""), "The description is empty.")
    }

    /// The server counts as JavaScript does, where one flag is 4 long: 51 of them are over.
    func testLengthIsCountedAsTheServerCountsIt() {
        XCTAssertNotNil(BugReportLimits.problem(title: String(repeating: "🇩🇰", count: 51), description: "d"))
        XCTAssertNil(BugReportLimits.problem(title: String(repeating: "🇩🇰", count: 50), description: "d"))
    }
}
