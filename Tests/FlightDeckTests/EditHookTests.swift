import XCTest

/// What each agent's pre-edit payload means (docs/superpowers/notes/2026-12-07-lock-hook-probes.md)
/// and what it is told when the edit must stop.
final class EditHookTests: XCTestCase {
    private typealias Hook = EditHook

    private func plan(_ agent: EditHook.Agent, _ json: String) -> EditHook.Plan? {
        EditHook.plan(agent: agent, stdin: Data(json.utf8))
    }

    private let thread = "01a1d10f-3644-7493-8c95-bf1c5a263e6b"

    private func codex(_ patch: String, tool: String = "apply_patch", cwd: String = "/repo") throws -> EditHook.Plan? {
        let object: [String: Any] = ["session_id": thread, "turn_id": "t", "agent_id": "subagent", "cwd": cwd,
                                     "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ["command": patch]]
        return EditHook.plan(agent: .codex, stdin: try JSONSerialization.data(withJSONObject: object))
    }

    // MARK: Claude

    func testClaudesEditToolsNameOneFile() {
        for tool in ["Edit", "Write", "MultiEdit"] {
            XCTAssertEqual(plan(.claude, #"{"session_id":"x","cwd":"/repo","hook_event_name":"PreToolUse","tool_name":"\#(tool)","tool_input":{"file_path":"/repo/a.swift","content":"x"}}"#),
                           .init(paths: ["/repo/a.swift"], threadID: nil), tool)
        }
        XCTAssertEqual(plan(.claude, #"{"cwd":"/repo","tool_name":"NotebookEdit","tool_input":{"notebook_path":"/repo/n.ipynb"}}"#)?.paths,
                       ["/repo/n.ipynb"])
    }

    func testARelativePathIsTakenFromTheCwd() {
        XCTAssertEqual(plan(.claude, #"{"cwd":"/repo/sub","tool_name":"Edit","tool_input":{"file_path":"a.swift"}}"#)?.paths, ["/repo/sub/a.swift"])
        XCTAssertNil(plan(.claude, #"{"tool_name":"Edit","tool_input":{"file_path":"a.swift"}}"#), "nothing to take it from")
        XCTAssertNil(plan(.claude, #"{"cwd":"repo","tool_name":"Edit","tool_input":{"file_path":"a.swift"}}"#))
    }

    func testAClaudeToolThatEditsNoFileIsAllowed() {
        XCTAssertNil(plan(.claude, #"{"cwd":"/repo","tool_name":"Bash","tool_input":{"command":"echo hi > /repo/a.swift"}}"#))
        XCTAssertNil(plan(.claude, #"{"cwd":"/repo","tool_name":"Read","tool_input":{"file_path":"/repo/a.swift"}}"#))
    }

    // MARK: Codex

    func testACodexPatchNamesEveryFileInItsHeaders() throws {
        let patch = "*** Begin Patch\n*** Update File: /repo/a.txt\n@@\n-alpha\n+beta\n*** Add File: b.txt\n+x\n*** Delete File: sub/c.txt\n*** End Patch"
        XCTAssertEqual(try codex(patch), .init(paths: ["/repo/a.txt", "/repo/b.txt", "/repo/sub/c.txt"], threadID: thread))
    }

    func testACodexRenameNamesBothPaths() throws {
        let patch = "*** Begin Patch\n*** Update File: a.txt\n*** Move to: c.txt\n@@\n-alpha\n+beta\n*** End Patch"
        XCTAssertEqual(try codex(patch)?.paths, ["/repo/a.txt", "/repo/c.txt"])
    }

    /// The patch's own content is not a header: a file about patches locks nothing but itself.
    func testOnlyAHeaderAtTheStartOfALineCounts() throws {
        let patch = "*** Begin Patch\n*** Update File: doc.md\n@@\n+*** Add File: fake.txt\n *** Delete File: fake2.txt\n-*** Move to: fake3.txt\n*** Update File: doc.md\n*** End Patch"
        XCTAssertEqual(try codex(patch)?.paths, ["/repo/doc.md"], "and a file named twice is asked about once")
    }

    func testACodexPatchWithWindowsLineEndsIsRead() throws {
        XCTAssertEqual(try codex("*** Begin Patch\r\n*** Update File: a.txt\r\n*** Move to: b.txt\r\n*** End Patch\r\n")?.paths, ["/repo/a.txt", "/repo/b.txt"])
    }

    func testAPatchOfManyFilesIsReadAtOnce() throws {
        let names = (0..<30_000).map { "sources/some/folder/file-\($0).swift" }
        let patch = (names + names).map { "*** Update File: \($0)" }.joined(separator: "\n")
        let started = ContinuousClock.now
        XCTAssertEqual(try codex(patch)?.paths, names.map { "/repo/" + $0 })
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    /// `tool_input.command` is also where codex puts a shell command.
    func testACodexShellCommandIsAllowed() throws {
        XCTAssertNil(try codex("cat <<'EOF'\n*** Update File: a.txt\nEOF", tool: "Bash"))
        XCTAssertNil(try codex("*** Begin Patch\n*** End Patch"), "a patch of nothing")
    }

    // MARK: agy and Grok

    func testAgysEditToolsNameOneFile() {
        for (tool, key) in [("write_file", "Path"), ("edit_file", "Path"), ("write_to_file", "TargetFile"),
                            ("replace_file_content", "TargetFile"), ("multi_replace_file_content", "TargetFile")] {
            XCTAssertEqual(plan(.gemini, #"{"conversationId":"x","hookEventName":"PreToolUse","cwd":"/repo","toolCall":{"id":"1","name":"\#(tool)","args":{"\#(key)":"/repo/a.txt","Target":"one"}}}"#),
                           .init(paths: ["/repo/a.txt"], threadID: nil), tool)
        }
        XCTAssertNil(plan(.gemini, #"{"cwd":"/repo","toolCall":{"name":"read_file","args":{"Path":"/repo/a.txt"}}}"#))
        XCTAssertNil(plan(.gemini, #"{"cwd":"/repo","toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}"#))
    }

    func testGroksEditToolNamesOneFile() {
        XCTAssertEqual(plan(.grok, #"{"hookEventName":"pre_tool_use","hook_event_name":"PreToolUse","sessionId":"x","cwd":"/repo","toolName":"search_replace","toolInput":{"file_path":"src/a.txt"},"toolInputTruncated":false}"#),
                       .init(paths: ["/repo/src/a.txt"], threadID: nil))
        XCTAssertNil(plan(.grok, #"{"cwd":"/repo","toolName":"run_terminal_command","toolInput":{"command":"npm test","file_path":"/repo/a"}}"#))
    }

    // MARK: Anything else is allowed

    func testAPayloadItCannotReadIsAllowed() {
        for agent in [EditHook.Agent.claude, .codex, .grok, .gemini] {
            for junk in ["", "not json", "[1]", "null", "7", "{}", #"{"tool_name":7}"#, #"{"tool_name":"Edit"}"#, #"{"tool_name":"Edit","tool_input":[]}"#,
                         #"{"cwd":"/r","tool_name":"Edit","tool_input":{"file_path":7}}"#, #"{"cwd":"/r","tool_name":"Edit","tool_input":{"file_path":""}}"#,
                         #"{"cwd":"/r","tool_name":"apply_patch","tool_input":{"command":["*** Add File: a"]}}"#,
                         #"{"toolName":"search_replace","toolInput":"cut off"}"#, #"{"toolCall":"x"}"#, #"{"toolCall":{"name":"edit_file"}}"#] {
                XCTAssertNil(plan(agent, junk), "\(agent) \(junk)")
            }
            XCTAssertNil(EditHook.plan(agent: agent, stdin: Data([0xff, 0xfe, 0x00, 0xd8])))
        }
    }

    func testAPathNoFileCouldHaveIsAllowed() {
        let long = "/" + String(repeating: "a", count: 5000)
        XCTAssertNil(plan(.claude, #"{"cwd":"/r","tool_name":"Edit","tool_input":{"file_path":"\#(long)"}}"#))
        XCTAssertNil(plan(.claude, #"{"cwd":"/r","tool_name":"Edit","tool_input":{"file_path":"/r/a\u0000b"}}"#))
    }

    // MARK: Deny

    private let reason = "Flight Deck: a/b \"c\" is being edited by X.\nDo one of these:"

    func testClaudeIsDeniedInItsOwnWords() {
        XCTAssertEqual(Hook.deny(agent: .claude, reason: reason), .init(
            stdout: #"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Flight Deck: a/b \"c\" is being edited by X.\nDo one of these:"}}"#,
            stderr: "", exitCode: 0))
    }

    func testGrokAndAgyAreDeniedOnStdout() {
        for agent in [EditHook.Agent.grok, .gemini] {
            XCTAssertEqual(Hook.deny(agent: agent, reason: reason), .init(
                stdout: #"{"decision":"deny","reason":"Flight Deck: a/b \"c\" is being edited by X.\nDo one of these:"}"#, stderr: "", exitCode: 0))
        }
    }

    func testCodexIsDeniedOnStderrWithExitTwo() {
        XCTAssertEqual(Hook.deny(agent: .codex, reason: reason), .init(stdout: "", stderr: reason, exitCode: 2))
    }

    /// Codex reads exit 2 with nothing on stderr as a hook that failed, not one that refused.
    func testADenialAlwaysSaysSomething() {
        for agent in [EditHook.Agent.claude, .codex, .grok, .gemini] {
            let out = Hook.deny(agent: agent, reason: " \n")
            XCTAssertTrue((out.stdout + out.stderr).contains("Flight Deck: another agent is editing this file."), "\(agent): \(out)")
        }
    }

    /// lock-edit.sh passes on only what starts so.
    func testEveryDenialStartsAsFlightDecks() {
        for said in ["a.txt is held.", "\n a.txt is held.", "Flight Deck: a.txt is held."] {
            XCTAssertEqual(Hook.deny(agent: .codex, reason: said).stderr, "Flight Deck: a.txt is held.")
            XCTAssertEqual(Hook.deny(agent: .grok, reason: said).stdout, #"{"decision":"deny","reason":"Flight Deck: a.txt is held."}"#)
            XCTAssertTrue(Hook.deny(agent: .claude, reason: said).stdout.contains(#""permissionDecisionReason":"Flight Deck: a.txt is held.""#))
        }
        XCTAssertEqual(Hook.deny(agent: .codex, reason: "Flight Deck refused it.").stderr, "Flight Deck: Flight Deck refused it.")
    }
}
