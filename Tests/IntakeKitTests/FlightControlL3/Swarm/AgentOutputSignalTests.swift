import XCTest
import IntakeKit

/// What an agent's own records say to Flight Control: `BLOCKED:` counts only in text the AGENT wrote,
/// never in the prompt that asked for it.
final class AgentOutputSignalTests: XCTestCase {
    private func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    /// Flight Deck refuses the edit itself, and knows it did. Text that says so may be a file an agent
    /// read, or an old tool's.
    func testGuardTextInATranscriptIsNotASignal() throws {
        let old = "mcp-agent-mail: file reservation conflict detected! Sources/Foo.swift conflicts with reservation 'Sources/*.swift' held by GreenFox"
        let new = "Flight Deck: Sources/Foo.swift is being edited by GreenFox (task t-1), who has not committed it yet."
        for msg in [old, new] {
            let claude: [String: Any] = ["type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t1", "is_error": true, "content": "Exit code 1\n" + msg]]]]
            let codex: [String: Any] = ["type": "event_msg", "payload": ["type": "exec_command_end", "stderr": msg, "aggregated_output": msg]]
            for record in [claude, codex] {
                let line = String(decoding: try JSONSerialization.data(withJSONObject: record, options: .withoutEscapingSlashes), as: UTF8.self)
                XCTAssertEqual(AgentOutputScan.signals(line: line, record: record), [])
            }
        }
    }

    func testBlockedCountsOnlyInTheAgentsOwnText() throws {
        let claude = try object(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Working.\nBLOCKED: Sources/Foo.swift is reserved by GreenFox"}]}}"#)
        XCTAssertEqual(AgentOutputScan.signals(line: "BLOCKED:", record: claude), [.blocked("Sources/Foo.swift is reserved by GreenFox")])
        let prompt = try object(#"{"type":"user","message":{"content":"If you are blocked, say so in one line that starts with BLOCKED:, then stop."}}"#)
        XCTAssertEqual(AgentOutputScan.signals(line: "BLOCKED:", record: prompt), [], "the task prompt is not the agent")
        let codex = try object(#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"BLOCKED: waiting on a.swift"}]}}"#)
        XCTAssertEqual(AgentOutputScan.signals(line: "BLOCKED:", record: codex), [.blocked("waiting on a.swift")])
    }

    /// One line of grok's `updates.jsonl`, as in the tests' `updates-plan-open.live.jsonl`.
    private func grok(_ kind: String, _ text: String) throws -> (line: String, record: [String: Any]) {
        let record: [String: Any] = ["timestamp": 1_793_808_167, "method": "session/update", "params": [
            "sessionId": "01a1a74c-28c9-7c20-b84c-2eba5e66813a",
            "update": ["sessionUpdate": kind, "content": ["type": "text", "text": text]]],
            "_meta": ["eventId": "01a1a74c-28c9-7c20-b84c-2eba5e66813a-1"]]
        return (String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self), record)
    }

    func testGroksOwnWordsAreRead() throws {
        func signals(_ kind: String, _ text: String) throws -> [AgentOutputSignal] {
            let said = try grok(kind, text)
            return AgentOutputScan.signals(line: said.line, record: said.record)
        }
        XCTAssertEqual(try signals("agent_message_chunk", "I need help.\nBLOCKED: which port?"), [.blocked("which port?")])
        XCTAssertEqual(try signals("agent_message_chunk", "BLOCKED: need credential: a key").last,
                       .need(NeedSignal(kind: .credential, what: "a key", probe: nil)))
        XCTAssertEqual(try signals("agent_message_chunk", "Done."), [.spoke])
        for kind in ["user_message_chunk", "agent_thought_chunk", "tool_call"] {
            XCTAssertEqual(try signals(kind, "BLOCKED: which port?"), [], kind)
        }
        let blocked = try grok("agent_message_chunk", "BLOCKED: which port?").line
        let thought = try grok("agent_thought_chunk", "Hm.").line
        XCTAssertEqual(AgentOutputScan.lastBlock(inLines: [blocked, thought])?.text, "which port?")
        XCTAssertNil(AgentOutputScan.lastBlock(inLines: [blocked, try grok("user_message_chunk", "8080").line]), "answered")
        XCTAssertNil(AgentOutputScan.lastBlock(inLines: [blocked, try grok("agent_message_chunk", "Never mind.").line]), "spoken past")
    }

    /// There is no real sample of agy's transcript here to read it by.
    func testWhoseWordsAreRead() {
        XCTAssertEqual(AgentID.allCases.filter { !AgentOutputScan.reads($0) }, [.gemini])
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
