import XCTest
@testable import GuideKit

/// Loads a captured claude payload. `cwd` replaces the payload's `"cwd"` so a hook finds a temp project.
func fixture(_ name: String, cwd: URL? = nil) -> Data {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/claude/\(name).json")
    var data = try! Data(contentsOf: url)
    if let cwd {
        var obj = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        obj["cwd"] = cwd.path
        data = try! JSONSerialization.data(withJSONObject: obj)
    }
    return data
}

final class HookCodecTests: XCTestCase {
    let codec = ClaudeHookCodec()

    func testDecodesAToolCall() throws {
        let i = try codec.decode(fixture("pretooluse-askuserquestion"), event: .preToolUse)
        XCTAssertEqual(i.event, .preToolUse)
        XCTAssertEqual(i.sessionID, "7f1c2a9e-3b4d-4e5f-8a6b-1c2d3e4f5a6b")
        XCTAssertEqual(i.cwd, "/Users/me/app")
        XCTAssertEqual(i.toolName, "AskUserQuestion")
        XCTAssertTrue(i.toolInputJSON?.contains("Which database") == true)
        XCTAssertFalse(i.continuationAfterBlock)
    }

    func testToolInputIsReserializedWithSortedKeys() throws {
        let i = try codec.decode(fixture("pretooluse-bash"), event: .preToolUse)
        XCTAssertEqual(i.toolInputJSON, #"{"command":"npm test","description":"Run tests"}"#)
    }

    func testDecodesAStop() throws {
        let i = try codec.decode(fixture("stop"), event: .stop)
        XCTAssertEqual(i.lastAssistantMessage, "The login page is built. Want me to deploy?")
        XCTAssertTrue(i.transcriptPath?.hasSuffix(".jsonl") == true)
        XCTAssertFalse(i.continuationAfterBlock)
        XCTAssertTrue(try codec.decode(fixture("stop-active"), event: .stop).continuationAfterBlock)
    }

    func testMalformedInputThrows() {
        XCTAssertThrowsError(try codec.decode(Data("{".utf8), event: .stop))
        XCTAssertThrowsError(try codec.decode(Data("[]".utf8), event: .stop))
    }

    func testEncodesTheThreeDecisions() throws {
        let allow = codec.encode(.allow, event: .preToolUse)
        XCTAssertEqual(allow.stdout, Data()); XCTAssertEqual(allow.exitCode, 0)

        let deny = codec.encode(.deny("no"), event: .preToolUse)
        let d = try JSONSerialization.jsonObject(with: deny.stdout) as! [String: [String: String]]
        XCTAssertEqual(d["hookSpecificOutput"], [
            "hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "no"])
        XCTAssertEqual(deny.exitCode, 0)

        let block = codec.encode(.block("stop"), event: .stop)
        let b = try JSONSerialization.jsonObject(with: block.stdout) as! [String: String]
        XCTAssertEqual(b, ["decision": "block", "reason": "stop"])
        XCTAssertEqual(block.exitCode, 0)
    }

    func testOnlyClaudeHasACodecForNow() {
        XCTAssertNotNil(HookCodecs.codec(for: .claude))
        for a in HookAgent.allCases where a != .claude { XCTAssertNil(HookCodecs.codec(for: a)) }
        XCTAssertEqual(HookCodecs.questionTools(for: .claude), ["AskUserQuestion"])
    }
}
