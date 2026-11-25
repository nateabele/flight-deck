import XCTest
@testable import FleetKit

/// `intake.tasks`: the desktop's task view over the wire. Optional and additive, so a request
/// without `fresh` and a reply without a history or a live status stay readable.
final class IntakeTasksWireTests: XCTestCase {
    private let intake = UUID()

    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private static let review = WireReleaseReview(
        state: "released", summary: "2 new tasks", canRelease: false, releaseButton: "Release", confirmation: "",
        tasks: [WireReviewTask(op: 0, id: "new:n1", title: "First", origin: "new", dependsOnIDs: [], neededByIDs: ["new:n2"],
                               status: "inProgress", holder: "PinkPelican", estimateMinutes: 25, elapsedMinutes: 3)],
        projectETA: WireProjectETA(minutes: 40, floorMinutes: 25, cap: 2, unestimated: 0, waitingOutside: 0))

    func testTasksIsARequestWithFreshSentOnlyWhenTrue() throws {
        let plain = FleetRequest.intakeTasks(id: intake)
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(plain)), plain)
        let json = try object(plain)
        XCTAssertEqual(json["op"] as? String, "intake.tasks")
        XCTAssertEqual(json["intake"] as? String, intake.uuidString)
        XCTAssertNil(json["fresh"], "absent unless true: a frame to an older Mac is the one it has always been")

        let fresh = FleetRequest.intakeTasks(id: intake, fresh: true)
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(fresh)), fresh)
        XCTAssertEqual(try object(fresh)["fresh"] as? Bool, true)
    }

    func testARequestFromAnOlderClientDecodesWithoutFresh() throws {
        let bytes = Data(#"{"op":"intake.tasks","intake":"\#(intake.uuidString)"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: bytes), .intakeTasks(id: intake, fresh: false))
    }

    func testTheReplyIsCorrelatedAndRoundTripsWithHistoryAndLiveStatus() throws {
        let tasks = WireIntakeTasks(
            review: Self.review,
            estimateHistory: [WireEstimateChange(task: "fd-1", from: nil, to: 25, source: "plan", at: Date(timeIntervalSince1970: 1_800_000_000)),
                              WireEstimateChange(task: "fd-1", from: 25, to: 40, source: "reestimate:1", reason: "bigger",
                                                 at: Date(timeIntervalSince1970: 1_800_000_900))],
            liveStatus: "stale")
        let frame = ServerFrame.intakeTasks(cid: 9, tasks)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
        XCTAssertEqual(frame.correlationID, 9)
        XCTAssertFalse(frame.continuesStream)
        XCTAssertNil(try object(frame)["seq"])
        XCTAssertEqual(try object(frame)["t"] as? String, "intakeTasks")
    }

    func testAReplyWithoutAHistoryOrLiveStatusDecodes() throws {
        let review = try JSONEncoder().encode(Self.review)
        let bytes = Data(#"{"review":\#(String(decoding: review, as: UTF8.self))}"#.utf8)
        let decoded = try JSONDecoder().decode(WireIntakeTasks.self, from: bytes)
        XCTAssertEqual(decoded.estimateHistory, [])
        XCTAssertNil(decoded.liveStatus)
        XCTAssertEqual(decoded.review, Self.review)
    }
}
