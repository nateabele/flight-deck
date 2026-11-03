import XCTest
import FleetKit

/// `TranscriptHit`'s cloud fields on the wire: an older Mac's payload decodes as a local hit,
/// and a cloud hit survives the trip with every field it carries.
final class TranscriptHitCloudWireTests: XCTestCase {
    func testTranscriptHitDecodesWithoutCloudFields() throws {
        let json = #"""
        {"rowID":7,"conversationID":"c1","projectPath":"/w/fd","conversationName":"n",
         "snippet":"s","timestamp":1800000000,"offset":12}
        """#
        let hit = try JSONDecoder().decode(TranscriptHit.self, from: Data(json.utf8))
        XCTAssertNil(hit.origin)
        XCTAssertNil(hit.repo)
        XCTAssertNil(hit.branch)
        XCTAssertNil(hit.cloudState)
        XCTAssertEqual(hit.agent, "claude")
    }

    func testTranscriptHitRoundTripsCloudFields() throws {
        let hit = TranscriptHit(
            rowID: 3, conversationID: "cse_abc", projectPath: "", conversationName: "Fix it",
            snippet: "s", timestamp: Date(timeIntervalSince1970: 1_800_000_000), offset: 4,
            origin: .cloud, repo: "orchard/beacon", branch: "main", cloudState: "idle"
        )
        let data = try JSONEncoder().encode(hit)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["origin"] as? String, "cloud", "the wire carries the raw string")
        XCTAssertEqual(try JSONDecoder().decode(TranscriptHit.self, from: data), hit)
    }

    func testALocalHitWritesNoCloudKeys() throws {
        let hit = TranscriptHit(
            rowID: 1, conversationID: "c1", projectPath: "/w/fd", conversationName: "n",
            snippet: "s", timestamp: Date(timeIntervalSince1970: 0), offset: 0
        )
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(hit)) as? [String: Any]
        )
        for key in ["origin", "repo", "branch", "cloudState"] {
            XCTAssertNil(object[key], "\(key) absent, not null: an older phone sees the bytes it always saw")
        }
    }

    func testAnUnknownOriginDecodesAsNilRatherThanFailingTheHit() throws {
        let json = #"""
        {"rowID":7,"conversationID":"c1","projectPath":"","conversationName":"n",
         "snippet":"s","timestamp":0,"offset":0,"origin":"elsewhere"}
        """#
        XCTAssertNil(try JSONDecoder().decode(TranscriptHit.self, from: Data(json.utf8)).origin)
    }
}
