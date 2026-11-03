import IntakeKit
import XCTest
@testable import FlightDeck

final class AgentCloudCatalogTests: XCTestCase {
    func testNonClaudeAgentsRefuseCloudCatalog() {
        for agent in [AgentID.codex, .grok, .gemini, .opencode] {
            XCTAssertNil(agent.cloudCatalog, "\(agent)")
        }
    }

    func testShortIDIsLastEightLowercased() {
        XCTAssertEqual(CloudSessionID(rawValue: "cse_01AdxweMSeSKXFzYANNbbX9N").shortID, "annbbx9n")
    }
}
