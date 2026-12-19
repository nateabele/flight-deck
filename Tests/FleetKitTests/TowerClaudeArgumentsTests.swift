import XCTest
@testable import FleetKit

final class TowerClaudeArgumentsTests: XCTestCase {
    private func args(effort: String? = nil) -> [String] {
        TowerClaudeArguments.build(model: "claude-haiku-5-5", effort: effort, system: "SYS", user: "USER", schema: "{}")
    }

    private func value(after flag: String, in a: [String]) -> String? {
        guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    func testLoadsNoToolsSettingsOrMCP() {
        let a = args()
        XCTAssertEqual(value(after: "-p", in: a), "USER")
        XCTAssertEqual(value(after: "--model", in: a), "claude-haiku-5-5")
        XCTAssertEqual(value(after: "--output-format", in: a), "json")
        XCTAssertEqual(value(after: "--json-schema", in: a), "{}")
        XCTAssertEqual(value(after: "--system-prompt", in: a), "SYS")
        XCTAssertEqual(value(after: "--tools", in: a), "")
        XCTAssertEqual(value(after: "--setting-sources", in: a), "")
        XCTAssertTrue(a.contains("--strict-mcp-config"))
        XCTAssertTrue(a.contains("--no-session-persistence"))
    }

    func testNoEffortFlagWhenNil() {
        XCTAssertFalse(args().contains("--effort"))
        XCTAssertEqual(value(after: "--effort", in: args(effort: "low")), "low")
    }
}

final class TowerClaudeOutputTests: XCTestCase {
    func testStructuredOutputIsReturned() throws {
        let out = Data(#"{"type":"result","is_error":false,"result":"","structured_output":{"say":"ok"}}"#.utf8)
        let data = try TowerClaudeOutput.parse(out)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? [String: String], ["say": "ok"])
    }

    func testIsErrorThrows() {
        let out = Data(#"{"type":"result","is_error":true,"result":"rate limited"}"#.utf8)
        XCTAssertThrowsError(try TowerClaudeOutput.parse(out)) {
            XCTAssertEqual($0 as? TowerClaudeOutputError, .reportedError)
        }
    }

    func testFallsBackToJSONResultText() throws {
        let out = Data(#"{"type":"result","is_error":false,"result":"{\"say\":\"hi\"}"}"#.utf8)
        let data = try TowerClaudeOutput.parse(out)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? [String: String], ["say": "hi"])
    }

    func testProseResultIsNotJSON() {
        let out = Data(#"{"type":"result","is_error":false,"result":"sure thing"}"#.utf8)
        XCTAssertThrowsError(try TowerClaudeOutput.parse(out)) {
            XCTAssertEqual($0 as? TowerClaudeOutputError, .notJSON)
        }
    }

    func testErrorsDoNotCarryTheModelsText() {
        for body in [#"{"is_error":true,"result":"SECRET request text"}"#, #"{"result":"SECRET request text"}"#] {
            XCTAssertThrowsError(try TowerClaudeOutput.parse(Data(body.utf8))) {
                XCTAssertFalse("\($0)".contains("SECRET"), "\($0)")
            }
        }
    }

    func testGarbageHasNoResult() {
        XCTAssertThrowsError(try TowerClaudeOutput.parse(Data("nope".utf8))) {
            XCTAssertEqual($0 as? TowerClaudeOutputError, .noResult)
        }
    }

    func testStreamJSONReadsTheResultEvent() throws {
        let lines = #"{"type":"system","session_id":"x"}"# + "\n" + #"{"type":"result","structured_output":{"say":"s"}}"# + "\n"
        let data = try TowerClaudeOutput.parse(Data(lines.utf8))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? [String: String], ["say": "s"])
    }
}
