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
            "Claude Code-credentials-1c2da10c")
        XCTAssertEqual(
            ClaudeCredentialReader.serviceName(forConfigHome: URL(fileURLWithPath: "/Users/me/.claude-robot-summer-camp"), isBuiltIn: false),
            "Claude Code-credentials-61ca39cc")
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

    // MARK: - The /usr/bin/security reader

    /// Records every invocation and answers with one canned exit status and stdout.
    private final class FakeSecurity: @unchecked Sendable {
        let status: Int32
        let output: Data
        private(set) var calls: [(URL, [String])] = []
        private(set) var timeouts: [TimeInterval] = []
        init(status: Int32, output: String = "") {
            self.status = status
            self.output = Data(output.utf8)
        }
        func run(_ tool: URL, _ arguments: [String], _ timeout: TimeInterval) throws -> (status: Int32, output: Data) {
            calls.append((tool, arguments))
            timeouts.append(timeout)
            return (status, output)
        }
    }

    private let fieldHome = URL(fileURLWithPath: "/Users/me/.claude-field-team")

    private func reader(_ fake: FakeSecurity) -> KeychainClaudeCredentialReader {
        KeychainClaudeCredentialReader(run: { try fake.run($0, $1, $2) })
    }

    /// The items' ACL lets only /usr/bin/security decrypt them without a prompt, so that is what
    /// runs — `find-generic-password -s <service> -w` and nothing else: read-only.
    func testReadsThroughSecurityFindGenericPassword() throws {
        let fake = FakeSecurity(status: 0, output: #"{"claudeAiOauth":{"accessToken":"tok","expiresAt":1793659298000}}"# + "\n")
        let token = try XCTUnwrap(reader(fake).token(forConfigHome: fieldHome, isBuiltIn: false))
        XCTAssertEqual(token.value, "tok")
        XCTAssertEqual(fake.calls.count, 1)
        XCTAssertEqual(fake.calls.first?.0.path, "/usr/bin/security")
        XCTAssertEqual(fake.calls.first?.1, ["find-generic-password", "-s", "Claude Code-credentials-1c2da10c", "-w"])
        XCTAssertEqual(fake.timeouts, [15])
    }

    /// `security` prints a password with non-printable bytes as bare hex.
    func testDecodesHexOutput() throws {
        let json = #"{"claudeAiOauth":{"accessToken":"tok"}}"#
        let hex = Data(json.utf8).map { String(format: "%02x", $0) }.joined()
        let token = try XCTUnwrap(reader(FakeSecurity(status: 0, output: hex + "\n")).token(forConfigHome: fieldHome, isBuiltIn: false))
        XCTAssertEqual(token.value, "tok")
    }

    /// Exit 44 is errSecItemNotFound: no login stored, not an error.
    func testExit44IsNoToken() throws {
        XCTAssertNil(try reader(FakeSecurity(status: 44)).token(forConfigHome: fieldHome, isBuiltIn: false))
    }

    func testOtherExitThrowsKeychainError() {
        XCTAssertThrowsError(try reader(FakeSecurity(status: 51)).token(forConfigHome: fieldHome, isBuiltIn: false)) {
            XCTAssertEqual($0 as? KeychainClaudeCredentialReader.KeychainError, .init(status: 51))
        }
    }

    /// R3. A `security` that never answers (a locked keychain, a prompt nobody sees) is killed
    /// at the deadline and read as a refusal, rather than holding the sync actor.
    func testASecurityThatNeverAnswersIsKilledAndReadAsARefusal() {
        let reader = KeychainClaudeCredentialReader(
            run: { _, _, timeout in
                try KeychainClaudeCredentialReader.runProcess(URL(fileURLWithPath: "/bin/sleep"), ["10"], timeout: timeout)
            },
            timeout: 0.3)
        let started = Date()
        XCTAssertThrowsError(try reader.token(forConfigHome: fieldHome, isBuiltIn: false)) {
            XCTAssertEqual($0 as? KeychainClaudeCredentialReader.KeychainError, .init(status: nil))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testTokenDescriptionHidesValue() {
        let token = CloudAccessToken(value: "tok", expiresAt: nil)
        XCTAssertFalse(String(describing: token).contains("tok"))
        XCTAssertFalse(String(reflecting: token).contains("tok"))
    }
}
