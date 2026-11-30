import XCTest
import IntakeKit

/// The guard's block message is an exact, capturable string (spike findings), and it reaches FD
/// inside an agent's own records — claude's transcript tool_result, codex's rollout exec output.
/// The scan reads every string leaf of a record, so it does not care which shape carries it; and
/// `BLOCKED:` counts only in text the AGENT wrote, never in the prompt that asked for it.
final class AgentOutputSignalTests: XCTestCase {
    private func capturedMessage() throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "guard-block", withExtension: "txt",
                                                           subdirectory: "Fixtures/FlightControlL3/Swarm"))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains(AgentOutputScan.guardMarker))
        return text
    }

    private func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testTheCapturedGuardMessageParses() throws {
        let blocks = AgentOutputScan.guardBlocks(in: try capturedMessage())
        XCTAssertEqual(blocks.count, 1)
        XCTAssertFalse(blocks[0].file.isEmpty)
        XCTAssertFalse(blocks[0].pattern.isEmpty)
        XCTAssertEqual(blocks[0].file, "Sources/Foo.swift")
        XCTAssertEqual(blocks[0].pattern, "Sources/*.swift")
        XCTAssertEqual(blocks[0].holder, "GreenFox")
        XCTAssertFalse(blocks[0].message.contains("\n"), "the drawer quotes one line")
    }

    func testTheSpikeMessageParsesExactly() {
        XCTAssertEqual(AgentOutputScan.guardBlocks(in: "Exit code 1\nmcp-agent-mail: file reservation conflict detected! widget.py conflicts with reservation 'widget.py' held by BlueFalcon\n"),
                       [GuardBlock(file: "widget.py", pattern: "widget.py", holder: "BlueFalcon",
                                   message: "mcp-agent-mail: file reservation conflict detected! widget.py conflicts with reservation 'widget.py' held by BlueFalcon")])
    }

    func testAClaudeToolResultCarriesIt() throws {
        let msg = "mcp-agent-mail: file reservation conflict detected! Sources/Foo.swift conflicts with reservation 'Sources/*.swift' held by GreenFox"
        let record: [String: Any] = ["type": "user", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "t1", "is_error": true, "content": "Exit code 1\n" + msg]]]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        XCTAssertEqual(AgentOutputScan.signals(line: line, record: record),
                       [.guardBlock(GuardBlock(file: "Sources/Foo.swift", pattern: "Sources/*.swift", holder: "GreenFox", message: msg))])
    }

    func testACodexExecEndCarriesItOnceEvenInTwoFields() throws {
        let msg = "mcp-agent-mail: file reservation conflict detected! a.swift conflicts with reservation 'a.swift' held by RedStone"
        let record: [String: Any] = ["type": "event_msg", "payload": ["type": "exec_command_end", "stderr": msg, "aggregated_output": msg]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        XCTAssertEqual(AgentOutputScan.signals(line: line, record: record).count, 1)
    }

    func testBlockedCountsOnlyInTheAgentsOwnText() throws {
        let claude = try object(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Working.\nBLOCKED: Sources/Foo.swift is reserved by GreenFox"}]}}"#)
        XCTAssertEqual(AgentOutputScan.signals(line: "BLOCKED:", record: claude), [.blocked("Sources/Foo.swift is reserved by GreenFox")])
        let prompt = try object(#"{"type":"user","message":{"content":"If you are blocked, say so in one line that starts with BLOCKED:, then stop."}}"#)
        XCTAssertEqual(AgentOutputScan.signals(line: "BLOCKED:", record: prompt), [], "the task prompt is not the agent")
        let codex = try object(#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"BLOCKED: waiting on a.swift"}]}}"#)
        XCTAssertEqual(AgentOutputScan.signals(line: "BLOCKED:", record: codex), [.blocked("waiting on a.swift")])
    }

    private func assistant(_ text: String) throws -> (line: String, record: [String: Any]) {
        let record: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]]
        return (String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self), record)
    }

    func testNeedLineEmitsNeed() throws {
        let said = try assistant("Stopping.\nBLOCKED: need credential: OpenAI test API key")
        XCTAssertEqual(AgentOutputScan.signals(line: said.line, record: said.record),
                       [.blocked("need credential: OpenAI test API key"),
                        .need(NeedSignal(kind: .credential, what: "OpenAI test API key", probe: nil))])
        let cased = try assistant("BLOCKED: Need Infra:  a staging database \nmore")
        XCTAssertTrue(AgentOutputScan.signals(line: cased.line, record: cased.record)
            .contains(.need(NeedSignal(kind: .infra, what: "a staging database", probe: nil))))
        let unknown = try assistant("BLOCKED: need decision: which retention?")
        XCTAssertTrue(AgentOutputScan.signals(line: unknown.line, record: unknown.record)
            .contains(.need(NeedSignal(kind: .approval, what: "which retention?", probe: nil))))
        let empty = try assistant("BLOCKED: need credential:   ")
        XCTAssertEqual(AgentOutputScan.signals(line: empty.line, record: empty.record), [.blocked("need credential:")])
    }

    /// Final review M9: `sign-off` (and `_` or `-` inside any kind) is the `signoff` kind, not an
    /// unknown one defaulting to approval; the line and the JSON agree.
    func testAHyphenatedKindNormalizes() throws {
        let line = try assistant("BLOCKED: need sign-off: the launch copy")
        XCTAssertEqual(AgentOutputScan.signals(line: line.line, record: line.record).last,
                       .need(NeedSignal(kind: .signoff, what: "the launch copy")))
        let underscore = try assistant("BLOCKED: need Sign_Off: the launch copy")
        XCTAssertEqual(AgentOutputScan.signals(line: underscore.line, record: underscore.record).last,
                       .need(NeedSignal(kind: .signoff, what: "the launch copy")))
        let json = try assistant("BLOCKED: waiting\n```fd-blocked\n{\"need\":{\"kind\":\"sign-off\",\"what\":\"the launch copy\"}}\n```")
        XCTAssertEqual(AgentOutputScan.signals(line: json.line, record: json.record).last,
                       .need(NeedSignal(kind: .signoff, what: "the launch copy")))
        XCTAssertEqual(NeedSignal.parse(blocked: "need in-fra: a db")?.kind, .infra)
    }

    func testNeedJSONEmitsProbe() throws {
        let text = "BLOCKED: need infra: staging db\n```fd-blocked\n{\"need\":{\"kind\":\"infra\",\"what\":\"Staging database\",\"probe\":{\"command\":\"pg_isready\",\"timeout_s\":5}}}\n```"
        let said = try assistant(text)
        let signals = AgentOutputScan.signals(line: said.line, record: said.record)
        XCTAssertEqual(signals.filter { if case .need = $0 { true } else { false } },
                       [.need(NeedSignal(kind: .infra, what: "Staging database", probe: .command("pg_isready", timeoutSeconds: 5)))],
                       "one need, the JSON's, since it can carry a probe")
        XCTAssertTrue(signals.contains(.blocked("need infra: staging db")))
    }

    func testPlainBlockedHasNoNeed() throws {
        let said = try assistant("BLOCKED: should retention be 1 year or 7?\n```fd-blocked\n{\"fields\":[{\"label\":\"Retention\",\"kind\":\"text\"}]}\n```")
        let signals = AgentOutputScan.signals(line: said.line, record: said.record)
        XCTAssertFalse(signals.contains { if case .need = $0 { true } else { false } })
        let sentence = try assistant("BLOCKED: need to know which retention applies")
        XCTAssertEqual(AgentOutputScan.signals(line: sentence.line, record: sentence.record), [.blocked("need to know which retention applies")])
    }

    /// The block that is stored is the message's LAST `BLOCKED:` line, so the need must be that
    /// line's: a question after a need line is a question, and the slot is not freed for it.
    func testTheNeedIsTheLastBlockedLines() throws {
        let questionLast = try assistant("BLOCKED: need credential: OpenAI key\nBLOCKED: which account should I use?")
        let signals = AgentOutputScan.signals(line: questionLast.line, record: questionLast.record)
        XCTAssertEqual(signals, [.blocked("need credential: OpenAI key"), .blocked("which account should I use?")])

        let needLast = try assistant("BLOCKED: which account?\nBLOCKED: need access: the billing dashboard")
        XCTAssertEqual(AgentOutputScan.signals(line: needLast.line, record: needLast.record).last,
                       .need(NeedSignal(kind: .access, what: "the billing dashboard")))

        let json = "{\"need\":{\"kind\":\"infra\",\"what\":\"Staging database\"}}"
        let jsonAfterQuestion = try assistant("BLOCKED: need infra: staging db\nBLOCKED: which region?\n```fd-blocked\n\(json)\n```")
        XCTAssertFalse(AgentOutputScan.signals(line: jsonAfterQuestion.line, record: jsonAfterQuestion.record)
            .contains { if case .need = $0 { true } else { false } }, "the question after the need line wins")
        let jsonWithPlainLine = try assistant("BLOCKED: I need a staging database\n```fd-blocked\n\(json)\n```")
        XCTAssertEqual(AgentOutputScan.signals(line: jsonWithPlainLine.line, record: jsonWithPlainLine.record).last,
                       .need(NeedSignal(kind: .infra, what: "Staging database")), "the JSON names the need for a plain line")
    }

    func testNeedInUserRecordIgnored() throws {
        let prompt = try object(#"{"type":"user","message":{"content":"BLOCKED: need credential: OpenAI test API key"}}"#)
        XCTAssertEqual(AgentOutputScan.signals(line: "BLOCKED:", record: prompt), [])
    }

    func testALineWithoutAMarkerIsNotParsed() throws {
        XCTAssertEqual(AgentOutputScan.signals(line: #"{"type":"assistant"}"#, record: ["type": "assistant"]), [])
    }
}
