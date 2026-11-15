import XCTest
@testable import FlightDeck

final class DialogAttributionTests: XCTestCase {
    private let sid = UUID()
    private func line(_ event: String, agent: String? = nil, tool: String = "Bash",
                      input: String = #"{"command":"rm -rf x"}"#, toolUseID: String? = nil) -> HookEventRecord {
        var obj = #"{"session_id":"\#(sid.uuidString.lowercased())","hook_event_name":"\#(event)","tool_name":"\#(tool)","tool_input":\#(input)"#
        if let agent { obj += #","agent_id":"\#(agent)","agent_type":"implementer""# }
        if let toolUseID { obj += #","tool_use_id":"\#(toolUseID)""# }
        return HookEventRecord.decode(obj + "}")!
    }

    func testAPermissionRequestCarryingItsIDsIsAttributedDirectly() {
        var a = DialogAttribution()
        XCTAssertEqual(a.apply(line("PermissionRequest", agent: "a28ad87b", toolUseID: "toolu_X")),
                       [.raised(sid, PendingDialog(agentID: "a28ad87b", callID: "toolu_X"))])
    }

    func testWithoutIDsItMatchesThePrecedingPreToolUse() {
        var a = DialogAttribution()
        _ = a.apply(line("PreToolUse", agent: "a1111111", input: #"{"command":"ls"}"#, toolUseID: "toolu_OTHER"))
        _ = a.apply(line("PreToolUse", agent: "a28ad87b", toolUseID: "toolu_X"))
        // A real subagent PermissionRequest carries agent_id but no tool_use_id.
        XCTAssertEqual(a.apply(line("PermissionRequest", agent: "a28ad87b")),
                       [.raised(sid, PendingDialog(agentID: "a28ad87b", callID: "toolu_X"))])
    }

    /// An id-less, agent-less request is the main agent's: a subagent's identical recent call
    /// must not steal it.
    func testAMainAgentRequestNeverMatchesASubagentsIdenticalCall() {
        var a = DialogAttribution()
        _ = a.apply(line("PreToolUse", toolUseID: "toolu_MAIN"))
        _ = a.apply(line("PreToolUse", agent: "a28ad87b", toolUseID: "toolu_SUB"))
        XCTAssertEqual(a.apply(line("PermissionRequest")),
                       [.raised(sid, PendingDialog(agentID: nil, callID: "toolu_MAIN"))])
    }

    func testTheMainAgentsDialogHasNoAgentID() {
        var a = DialogAttribution()
        _ = a.apply(line("PreToolUse", toolUseID: "toolu_MAIN"))
        XCTAssertEqual(a.apply(line("PermissionRequest")),
                       [.raised(sid, PendingDialog(agentID: nil, callID: "toolu_MAIN"))])
    }

    /// Review Focus 3: never guess.
    func testNoPermissionRequestMeansNoPendingDialog() {
        var a = DialogAttribution()
        XCTAssertEqual(a.apply(line("PreToolUse", agent: "a28ad87b", toolUseID: "toolu_X")), [])
        XCTAssertEqual(a.apply(line("PermissionRequest", agent: "a28ad87b",
                                    input: #"{"command":"never seen"}"#)), [],
                       "no matching PreToolUse and no tool_use_id: nothing is attributed")
    }

    /// Review Focus 4: a new user turn means the main agent's old dialog is gone — the only
    /// way to submit one past it is Esc, which fires no hook.
    func testUserPromptSubmitClearsTheMainAgentsPendingDialog() {
        var a = DialogAttribution()
        _ = a.apply(line("PermissionRequest", toolUseID: "toolu_X"))
        let changes = a.apply(line("UserPromptSubmit"))
        XCTAssertEqual(changes.first, .cleared(sid))
        guard case .promptSubmitted(let id, _)? = changes.last else {
            return XCTFail("expected promptSubmitted")
        }
        XCTAssertEqual(id, sid)
        XCTAssertEqual(a.apply(line("PostToolUse", toolUseID: "toolu_X")), [], "already cleared")
    }

    /// "The Plan" (2026-10-09): a background task finishing is delivered to the parent as a
    /// new user turn, with a subagent's dialog still on screen. That turn says nothing about
    /// the subagent's dialog, which stays attributed until its own PostToolUse.
    func testASubagentsDialogOutlivesTheParentsNextTurn() {
        var a = DialogAttribution()
        _ = a.apply(line("PermissionRequest", agent: "a28ad87b", toolUseID: "toolu_X"))
        let changes = a.apply(line("UserPromptSubmit"))
        XCTAssertEqual(changes.count, 1)
        guard case .promptSubmitted? = changes.first else { return XCTFail("expected promptSubmitted") }
        XCTAssertEqual(a.apply(line("PostToolUse", agent: "a28ad87b", toolUseID: "toolu_X")), [.cleared(sid)])
    }

    func testPostToolUseForTheAttributedCallClearsIt() {
        var a = DialogAttribution()
        _ = a.apply(line("PermissionRequest", agent: "a28ad87b", toolUseID: "toolu_X"))
        XCTAssertEqual(a.apply(line("PostToolUse", agent: "a28ad87b", toolUseID: "toolu_X")), [.cleared(sid)])
    }

    // MARK: Parallel calls ("Prep", 2026-11-15)

    /// The hook lines exactly as a web-fetch subagent wrote them: five parallel WebFetches,
    /// each `PreToolUse` then its id-less `PermissionRequest`. claude draws the FIRST dialog.
    private func prepBatch(_ a: inout DialogAttribution) -> [DialogAttribution.Change] {
        var changes: [DialogAttribution.Change] = []
        for n in 1...5 {
            let input = #"{"url":"https://example.com/\#(n)"}"#
            changes += a.apply(line("PreToolUse", agent: "a0de53b1", tool: "WebFetch", input: input,
                                    toolUseID: "toolu_\(n)"))
            changes += a.apply(line("PermissionRequest", agent: "a0de53b1", tool: "WebFetch", input: input))
        }
        return changes
    }

    func testParallelRequestsNameTheOldestDialogNotTheNewest() {
        var a = DialogAttribution()
        XCTAssertEqual(prepBatch(&a), [.raised(sid, PendingDialog(agentID: "a0de53b1", callID: "toolu_1"))],
                       "only the first request moves the front; the rest queue behind it")
        XCTAssertEqual(a.pendingDialogs[sid]?.callID, "toolu_1")
    }

    func testAnsweringTheFrontNamesTheNextQueuedDialog() {
        var a = DialogAttribution()
        _ = prepBatch(&a)
        XCTAssertEqual(a.apply(line("PostToolUse", agent: "a0de53b1", tool: "WebFetch", toolUseID: "toolu_1")),
                       [.raised(sid, PendingDialog(agentID: "a0de53b1", callID: "toolu_2"))])
    }

    func testAQueuedCallFinishingDoesNotMoveTheFront() {
        var a = DialogAttribution()
        _ = prepBatch(&a)
        XCTAssertEqual(a.apply(line("PostToolUse", agent: "a0de53b1", tool: "WebFetch", toolUseID: "toolu_4")), [])
        XCTAssertEqual(a.pendingQueues[sid]?.map(\.callID), ["toolu_1", "toolu_2", "toolu_3", "toolu_5"])
    }

    /// Two parallel calls with the same tool and input: each request takes a different call.
    func testIdenticalParallelCallsAreTwoDialogs() {
        var a = DialogAttribution()
        _ = a.apply(line("PreToolUse", agent: "a28ad87b", toolUseID: "toolu_A"))
        _ = a.apply(line("PreToolUse", agent: "a28ad87b", toolUseID: "toolu_B"))
        _ = a.apply(line("PermissionRequest", agent: "a28ad87b"))
        _ = a.apply(line("PermissionRequest", agent: "a28ad87b"))
        XCTAssertEqual(Set(a.pendingQueues[sid]?.map(\.callID) ?? []), ["toolu_A", "toolu_B"])
    }

    func testTheMacsAnswerAndAnEndedWaitEachAdvanceTheQueue() {
        var a = DialogAttribution()
        _ = prepBatch(&a)
        XCTAssertEqual(a.resolve(sid, callID: "toolu_1")?.callID, "toolu_2")
        XCTAssertEqual(a.retireFront(sid)?.callID, "toolu_3")
        XCTAssertEqual(a.pendingDialogs[sid]?.callID, "toolu_3")
    }
}
