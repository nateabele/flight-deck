import XCTest
import IntakeKit

/// A blocked agent's questions become fields on the task's card (`fd-blocked`), and the card's
/// answers go back to the agent as one prompt.
final class BlockerFormTests: XCTestCase {
    private let message = """
        BLOCKED: recovery semantics need decisions
        ```fd-blocked
        {"fields":[
          {"id":"retention","label":"Audit log retention","kind":"choice","options":["1 year","7 years"]},
          {"id":"stores","label":"Stores with a 15-minute RPO","kind":"multi","options":["SQLite","S3","Postgres"]},
          {"id":"lock","label":"Object Lock approved","kind":"check"},
          {"id":"region","label":"Alternate region","kind":"text"},
          {"id":"why","label":"Acknowledgment-loss policy","kind":"longText"}
        ]}
        ```
        """

    func testEveryKindParses() throws {
        let form = try XCTUnwrap(BlockerForm.parse(in: message))
        XCTAssertEqual(form.fields.map(\.kind), [.choice, .multi, .check, .text, .longText])
        XCTAssertEqual(form.fields[0], BlockerField(id: "retention", label: "Audit log retention", kind: .choice, options: ["1 year", "7 years"]))
        XCTAssertEqual(form.fields[1].options, ["SQLite", "S3", "Postgres"])
        XCTAssertEqual(form.fields[2].options, [], "a check has no options")
    }

    func testNoFenceOrBadJSONIsNoForm() {
        XCTAssertNil(BlockerForm.parse(in: "BLOCKED: needs a key"))
        XCTAssertNil(BlockerForm.parse(in: "BLOCKED: x\n```fd-blocked\n{not json\n```"))
        XCTAssertNil(BlockerForm.parse(in: "BLOCKED: x\n```json\n{\"fields\":[{\"label\":\"A\",\"kind\":\"text\"}]}\n```"),
                     "only an fd-blocked fence")
        XCTAssertNotNil(BlockerForm.parse(in: "BLOCKED: x\n```fd-blocked\n{\"fields\":[{\"label\":\"A\",\"kind\":\"text\"}]}"),
                        "a fence left open at the end still counts")
    }

    func testFieldsThatCannotShowAreDroppedNotTheForm() throws {
        let form = try XCTUnwrap(BlockerForm.parse(in: """
            ```fd-blocked
            {"fields":[
              {"label":"One option","kind":"choice","options":["only"]},
              {"label":"  ","kind":"text"},
              {"label":"Unknown","kind":"slider"},
              {"label":"Name   it\\nplease","kind":"text"},
              {"id":"dup","label":"A","kind":"check"},
              {"id":"dup","label":"B","kind":"check"},
              {"label":"Picks","kind":"multi","options":["a","a"," ","b"]}
            ]}
            ```
            """))
        XCTAssertEqual(form.fields.map(\.label), ["Name it please", "A", "B", "Picks"])
        XCTAssertEqual(form.fields[0].id, "field4", "a missing id is made from the position")
        XCTAssertEqual(form.fields[1].id, "dup")
        XCTAssertEqual(form.fields[2].id, "dup_", "ids stay unique")
        XCTAssertEqual(form.fields[3].options, ["a", "b"])
    }

    func testCapsHold() throws {
        let fields = (0..<20).map { #"{"label":"Q\#($0)","kind":"choice","options":[\#((0..<15).map { "\"o\($0)\"" }.joined(separator: ","))]}"# }
        let form = try XCTUnwrap(BlockerForm.parse(in: "```fd-blocked\n{\"fields\":[\(fields.joined(separator: ","))]}\n```"))
        XCTAssertEqual(form.fields.count, BlockerForm.maxFields)
        XCTAssertEqual(form.fields[0].options.count, BlockerForm.maxOptions)
    }

    func testATildeFenceAndALongerBacktickFenceBothWork() {
        XCTAssertNotNil(BlockerForm.parse(in: "~~~fd-blocked\n{\"fields\":[{\"label\":\"A\",\"kind\":\"text\"}]}\n~~~"))
        XCTAssertNotNil(BlockerForm.parse(in: "````fd-blocked\n{\"fields\":[{\"label\":\"A\",\"kind\":\"text\"}]}\n````"))
        XCTAssertNil(BlockerForm.parse(in: "````fd-blocked\n{\"fields\":[{\"label\":\"A\",\"kind\":\"text\"}]}\n```"), "a shorter run does not close it")
    }

    func testTheReplyNamesEveryFieldInOrder() throws {
        let form = try XCTUnwrap(BlockerForm.parse(in: message))
        let text = BlockerReply.text(summary: "recovery semantics need decisions", form: form,
                                     answers: ["retention": .choice("7 years"), "stores": .multi(["S3", "SQLite"]),
                                               "lock": .check(true), "why": .text("Lose nothing\nacknowledged.")],
                                     note: "  Ask me if unsure.  ")
        XCTAssertEqual(text, """
            Answers to your BLOCKED: recovery semantics need decisions

            - Audit log retention: 7 years
            - Stores with a 15-minute RPO: SQLite, S3
            - Object Lock approved: yes
            - Alternate region: (no answer)
            - Acknowledgment-loss policy: \("")
              Lose nothing
              acknowledged.

            Notes:
            Ask me if unsure.

            Continue the task with this. If you are still blocked, say so again in a new BLOCKED: line.
            """)
    }

    func testAFreeTextReplyWithNoForm() {
        XCTAssertEqual(BlockerReply.text(summary: "needs a key", form: nil, answers: [:], note: "I set it in ~/.zshenv."), """
            Reply to your BLOCKED: needs a key

            I set it in ~/.zshenv.

            Continue the task with this. If you are still blocked, say so again in a new BLOCKED: line.
            """)
    }

    func testPastedLineEndingsAndControlsAreCleaned() {
        let text = BlockerReply.text(summary: "s", form: nil, answers: [:], note: "one\r\ntwo\rthree\u{1B}[0m\u{07}")
        XCTAssertTrue(text.contains("one\ntwo\nthree[0m"))
        XCTAssertFalse(text.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" })
    }

    func testHasContent() throws {
        let form = try XCTUnwrap(BlockerForm.parse(in: message))
        XCTAssertFalse(BlockerReply.hasContent(form: form, answers: [:], note: " \n"))
        XCTAssertFalse(BlockerReply.hasContent(form: form, answers: ["lock": .check(false), "region": .text("  ")], note: ""))
        XCTAssertTrue(BlockerReply.hasContent(form: form, answers: ["lock": .check(true)], note: ""))
        XCTAssertTrue(BlockerReply.hasContent(form: nil, answers: [:], note: "go"))
    }

    // MARK: - The scan

    private func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func claudeLine(_ text: String) throws -> String {
        let record: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
    }

    func testTheScanCarriesTheFormRightAfterItsBlockedLine() throws {
        let line = try claudeLine(message)
        let signals = AgentOutputScan.signals(line: line, record: try object(line))
        XCTAssertEqual(signals.count, 2)
        XCTAssertEqual(signals.first, .blocked("recovery semantics need decisions"))
        guard case .blockerForm(let form)? = signals.last else { return XCTFail("no form in \(signals)") }
        XCTAssertEqual(form.fields.count, 5)
    }

    func testWordsWithoutABlockedLineSaySpoke() throws {
        let line = try claudeLine("```fd-blocked\n{\"fields\":[{\"label\":\"A\",\"kind\":\"text\"}]}\n```")
        XCTAssertEqual(AgentOutputScan.signals(line: line, record: try object(line)), [.spoke], "a form alone is no block")
        let tool = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{}}]}}"#
        XCTAssertEqual(AgentOutputScan.signals(line: tool, record: try object(tool)), [], "a tool call is not words")
        let user = #"{"type":"user","message":{"content":"assistant"}}"#
        XCTAssertEqual(AgentOutputScan.signals(line: user, record: try object(user)), [])
    }

    func testTheLastAssistantTextDecidesTheSeed() throws {
        let user = #"{"type":"user","message":{"content":"If you are blocked, say so in one line that starts with BLOCKED:"}}"#
        let tool = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{}}]}}"#
        let blocked = try claudeLine(message)
        let seed = try XCTUnwrap(AgentOutputScan.lastBlock(inLines: [user, blocked, tool, "not json"]))
        XCTAssertEqual(seed.text, "recovery semantics need decisions")
        XCTAssertEqual(seed.form?.fields.count, 5)

        let answered = #"{"type":"user","message":{"content":[{"type":"text","text":"Use 7 years."}]}}"#
        XCTAssertNil(AgentOutputScan.lastBlock(inLines: [blocked, answered]), "a person answered after it")
        let toolResult = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"ok"}]}}"#
        XCTAssertNotNil(AgentOutputScan.lastBlock(inLines: [blocked, toolResult]), "a tool result is not an answer")
        let codexUser = #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"go on"}]}}"#
        XCTAssertNil(AgentOutputScan.lastBlock(inLines: [blocked, codexUser]))

        let after = try claudeLine("Done: the task is closed.")
        XCTAssertNil(AgentOutputScan.lastBlock(inLines: [blocked, after]), "spoken past")
        XCTAssertNil(AgentOutputScan.lastBlock(inLines: [user]))

        let codex = #"{"type":"event_msg","payload":{"type":"agent_message","message":"BLOCKED: set LARKOS_TEST_OPENAI_API_KEY"}}"#
        XCTAssertEqual(AgentOutputScan.lastBlock(inLines: [codex])?.text, "set LARKOS_TEST_OPENAI_API_KEY")
        XCTAssertNil(AgentOutputScan.lastBlock(inLines: [codex])?.form)
    }
}
