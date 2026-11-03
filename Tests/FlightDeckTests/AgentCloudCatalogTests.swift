import IntakeKit
import XCTest
@testable import FlightDeck

final class AgentCloudCatalogTests: XCTestCase {
    func testNonClaudeAgentsRefuseCloudCatalog() {
        for agent in [AgentID.codex, .grok, .gemini, .opencode] {
            XCTAssertNil(agent.cloudCatalog, "\(agent)")
        }
    }

    /// I3. An untitled session still has a name to show and to `/rename` its teleport to.
    func testUntitledSessionsFallBackToRepoAndShortID() {
        let id = CloudSessionID(rawValue: "cse_01AdxweMSeSKXFzYANNbbX9N")
        XCTAssertEqual(CloudSessionSummary.displayTitle("", id: id, repo: "acme/app"), "acme/app · annbbx9n")
        XCTAssertEqual(CloudSessionSummary.displayTitle("  ", id: id, repo: nil), "Cloud session annbbx9n")
        XCTAssertEqual(CloudSessionSummary.displayTitle("Fix it", id: id, repo: "acme/app"), "Fix it")
    }

    func testShortIDIsLastEightLowercased() {
        XCTAssertEqual(CloudSessionID(rawValue: "cse_01AdxweMSeSKXFzYANNbbX9N").shortID, "annbbx9n")
    }
}
