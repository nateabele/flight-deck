import XCTest
@testable import FlightDeck

final class ClaudeCredentialReaderTests: XCTestCase {
    func testServiceNameBuiltIn() {
        let home = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude")
        XCTAssertEqual(ClaudeCredentialReader.serviceName(forConfigHome: home, isBuiltIn: true), "Claude Code-credentials")
    }

    func testServiceNameHashesConfigDir() {
        XCTAssertEqual(
            ClaudeCredentialReader.serviceName(forConfigHome: URL(fileURLWithPath: "/Users/me/.claude-field-team"), isBuiltIn: false),
            "Claude Code-credentials-05ba3f0c")
        XCTAssertEqual(
            ClaudeCredentialReader.serviceName(forConfigHome: URL(fileURLWithPath: "/Users/me/.claude-robot-summer-camp"), isBuiltIn: false),
            "Claude Code-credentials-c1172b99")
    }

    func testParseReadsTokenAndExpiry() throws {
        let json = #"{"claudeAiOauth":{"accessToken":"tok","expiresAt":1793659298000,"refreshToken":"r"}}"#
        let token = try XCTUnwrap(ClaudeCredentialReader.parse(Data(json.utf8)))
        XCTAssertEqual(token.value, "tok")
        XCTAssertEqual(token.expiresAt, Date(timeIntervalSince1970: 1793659298))
    }

    func testParseMissingOAuthReturnsNil() throws {
        XCTAssertNil(try ClaudeCredentialReader.parse(Data("{}".utf8)))
    }

    func testTokenDescriptionHidesValue() {
        let token = ClaudeAccessToken(value: "tok", expiresAt: nil)
        XCTAssertFalse(String(describing: token).contains("tok"))
        XCTAssertFalse(String(reflecting: token).contains("tok"))
    }
}
