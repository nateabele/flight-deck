import XCTest
@testable import FleetKit

/// `landing.request` and `WireSwarm.landing`: the exact keys on the wire, and what an older or newer
/// peer makes of them.
final class LandingWireTests: XCTestCase {
    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private let landing = WireLanding(stage: "testing", line: "Landing wave 2 · running tests", wave: 2,
                                      since: Date(timeIntervalSince1970: 1_800_000_000), needsYou: false)

    func testTheRequestAndReplyRoundTrip() throws {
        let request = FleetRequest.landing(WireLandingRequest(op: "blame", project: "/tmp/p", intake: "1a2b3c4d", tasks: ["fd-1"],
                                                              title: "t", text: "why"))
        let json = try object(request)
        XCTAssertEqual(json["op"] as? String, "landing.request")
        XCTAssertEqual((json["landing"] as? [String: Any])?["op"] as? String, "blame")
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)

        let row = WireLandingRow(intake: UUID(), title: "History", branch: "fc/history-1a2b3c4d", worktree: "/tmp/p.fc/history-1a2b3c4d",
                                 landing: landing, log: "/tmp/gate.log")
        let frame = ServerFrame.landing(cid: 7, WireLandingReply(status: "ok", text: "said", landings: [row]))
        XCTAssertEqual(try object(frame)["t"] as? String, "landing")
        XCTAssertEqual(frame.correlationID, 7)
        XCTAssertFalse(frame.continuesStream)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
    }

    func testAnAnswerCanNameTheQuestionItIsAbout() throws {
        let request = FleetRequest.landing(WireLandingRequest(op: "not-ours", text: "why", about: "9e107d9d372b"))
        XCTAssertEqual((try object(request)["landing"] as? [String: Any])?["about"] as? String, "9e107d9d372b")
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)
        let without = WireLandingRequest(op: "not-ours", text: "why")
        XCTAssertNil(try object(without)["about"], "absent, not null")
        XCTAssertEqual(try JSONDecoder().decode(WireLandingRequest.self, from: Data(#"{"op":"not-ours","text":"why"}"#.utf8)), without)
    }

    func testAnUnknownLandingOpStillDecodes() throws {
        let text = #"{"op":"landing.request","landing":{"op":"teleport"}}"#
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: Data(text.utf8)), .landing(WireLandingRequest(op: "teleport")))
        let reply = #"{"t":"landing","cid":1,"landing":{"status":"from-the-future","landings":[]}}"#
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: Data(reply.utf8)),
                       .landing(cid: 1, WireLandingReply(status: "from-the-future")))
    }

    func testASwarmWithoutALandingDecodesAndOneWithItRoundTrips() throws {
        let older = #"{"state":"running","summary":"swarm 1/2","agents":[],"meters":[],"waiting":0}"#
        var swarm = try JSONDecoder().decode(WireSwarm.self, from: Data(older.utf8))
        XCTAssertNil(swarm.landing)
        XCTAssertNil(try object(swarm)["landing"], "absent, not null, when nothing lands")
        swarm.landing = landing
        XCTAssertEqual(try JSONDecoder().decode(WireSwarm.self, from: JSONEncoder().encode(swarm)), swarm)
    }

    func testAnIntakeWithoutLandingNeedsYouDecodesAndOneWithItRoundTrips() throws {
        var summary = WireIntakeSummary(id: UUID(), title: "t", state: "released", needsAttention: false,
                                        createdAt: Date(timeIntervalSince1970: 0), execution: "landing")
        var review = WireReleaseReview(state: "released", summary: "s", canRelease: false, releaseButton: "b", confirmation: "c",
                                       execution: "landing")
        XCTAssertNil(try object(summary)["landingNeedsYou"]); XCTAssertNil(try object(review)["landingNeedsYou"])
        XCTAssertEqual(try JSONDecoder().decode(WireIntakeSummary.self, from: JSONEncoder().encode(summary)), summary)
        XCTAssertEqual(try JSONDecoder().decode(WireReleaseReview.self, from: JSONEncoder().encode(review)), review)
        summary.landingNeedsYou = true; review.landingNeedsYou = true
        XCTAssertEqual(try object(summary)["landingNeedsYou"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(WireIntakeSummary.self, from: JSONEncoder().encode(summary)), summary)
        XCTAssertEqual(try JSONDecoder().decode(WireReleaseReview.self, from: JSONEncoder().encode(review)), review)
    }

    /// The phone sends the default claim, and draws a landing. Without the claim the Mac would tell it
    /// "executing", or "blocked" for a landing that has stopped.
    func testTheLandingStateIsClaimedByDefault() {
        XCTAssertEqual(FleetCapability.landingState, "landingState")
        XCTAssertTrue(FleetCapability.supported.contains(FleetCapability.landingState))
    }
}
