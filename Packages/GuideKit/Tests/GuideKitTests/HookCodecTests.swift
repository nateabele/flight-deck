import XCTest
@testable import GuideKit

/// Loads an agent's hook payload. codex's and grok's were captured from a real
/// turn (`scripts/adapterprobe/hookprobe.py`: claude 2.1.347, codex-cli 0.177.4, grok 1.0.30) with
/// ids and paths replaced. Claude's two Stops are synthetic, not captured: the real shape with the message text replaced by the offer
/// these tests judge, and `stop-active` is `stop` with its flag flipped by hand. claude's tool calls are written by hand too. `cwd` replaces the payload's `"cwd"` so a hook finds a temp project.
func fixture(_ name: String, agent: HookAgent = .claude, cwd: URL? = nil) -> Data {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/\(agent.rawValue)/\(name).json")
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

    // MARK: codex and grok

    private func decode(_ name: String, _ agent: HookAgent, _ event: HookEvent) throws -> HookInput {
        try XCTUnwrap(HookCodecs.codec(for: agent), "\(agent) has no codec").decode(fixture(name, agent: agent), event: event)
    }

    func testCodexStopPayloadDecodes() throws { try assertStopDecodes(.codex) }
    func testGrokStopPayloadDecodes() throws { try assertStopDecodes(.grok) }

    /// The flag is what keeps the gate to one block a turn, and the message is what it judges. An
    /// agent whose codec missed either would be trapped or never gated.
    private func assertStopDecodes(_ agent: HookAgent) throws {
        let first = try decode("stop", agent, .stop)
        XCTAssertEqual(first.lastAssistantMessage, "All done. Want me to continue?")
        XCTAssertFalse(first.continuationAfterBlock)
        XCTAssertEqual(first.sessionID, "7f1c2a9e-3b4d-4e5f-8a6b-1c2d3e4f5a6b")
        XCTAssertEqual(first.cwd, "/Users/me/app")
        XCTAssertTrue(first.transcriptPath?.hasSuffix(".jsonl") == true)
        let second = try decode("stop-active", agent, .stop)
        XCTAssertEqual(second.lastAssistantMessage, "CONTINUED")
        XCTAssertTrue(second.continuationAfterBlock)
    }

    func testCodexAndGrokToolCallsDecode() throws {
        for (agent, question, shell) in [(HookAgent.codex, "request_user_input_async", "Bash"),
                                         (.grok, "ask_user_question", "run_terminal_command")] {
            let asked = try decode("pretooluse-question", agent, .preToolUse)
            XCTAssertEqual(asked.toolName, question)
            XCTAssertTrue(asked.toolInputJSON?.contains("Red or blue?") == true, "\(agent)")
            XCTAssertTrue(HookCodecs.questionTools(for: agent).contains(question), "\(agent)")
            let ran = try decode("pretooluse-shell", agent, .preToolUse)
            XCTAssertEqual(ran.toolName, shell)
            XCTAssertFalse(HookCodecs.questionTools(for: agent).contains(shell), "\(agent)")
        }
    }

    /// The answers the probe gave, which codex and grok were seen to obey.
    func testCodexDenyIsHonoredFormat() throws { try assertAnswersAreTheHonoredOnes(.codex) }
    func testGrokDenyIsHonoredFormat() throws { try assertAnswersAreTheHonoredOnes(.grok) }

    private func assertAnswersAreTheHonoredOnes(_ agent: HookAgent) throws {
        let codec = try XCTUnwrap(HookCodecs.codec(for: agent), "\(agent) has no codec")
        let deny = codec.encode(.deny("no"), event: .preToolUse)
        XCTAssertEqual(String(decoding: deny.stdout, as: UTF8.self),
                       #"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"no"}}"#)
        let block = codec.encode(.block("go on"), event: .stop)
        XCTAssertEqual(String(decoding: block.stdout, as: UTF8.self), #"{"decision":"block","reason":"go on"}"#)
        let allow = codec.encode(.allow, event: .stop)
        XCTAssertEqual(allow.stdout, Data())
        XCTAssertEqual([deny.exitCode, block.exitCode, allow.exitCode], [0, 0, 0])
    }

    /// agy could not be probed and OpenCode has no such hook. A codec guessed for either would
    /// deny or block on a payload it misread.
    func testAnAgentTheProbeDidNotProveHasNoCodec() {
        for agent in [HookAgent.gemini, .opencode] {
            XCTAssertNil(HookCodecs.codec(for: agent))
            XCTAssertEqual(HookCodecs.questionTools(for: agent), [])
        }
        XCTAssertEqual(HookCodecs.questionTools(for: .claude), ["AskUserQuestion"])
    }
}
