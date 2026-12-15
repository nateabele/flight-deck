import FleetKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// `/switch-account` in a codex or grok tab: the prompt matcher, what each agent's hook prints,
/// the files and thread config that install the hook, and the picker's rows. The socket half is
/// `AccountSwitchTests` (pick and switch over a real control socket, the grok card).
final class AccountPromptHookTests: XCTestCase {
    private func payload(_ prompt: String, session: String? = nil) throws -> Data {
        var object: [String: Any] = ["prompt": prompt, "hook_event_name": "UserPromptSubmit", "cwd": "/p"]
        if let session { object["session_id"] = session }
        return try JSONSerialization.data(withJSONObject: object)
    }

    // MARK: Matcher

    func testItMatchesTheSlashAndDollarFormsWithAndWithoutAnArgument() {
        typealias Hook = AccountPromptHook
        XCTAssertEqual(Hook.request(forPrompt: "/switch-account"), .pick)
        XCTAssertEqual(Hook.request(forPrompt: "$switch-account"), .pick)
        XCTAssertEqual(Hook.request(forPrompt: "$flightdeck-switch-account"), .pick)
        XCTAssertEqual(Hook.request(forPrompt: "/flightdeck-switch-account"), .pick)
        XCTAssertEqual(Hook.request(forPrompt: "/switch-account work@example.com"), .switch(target: "work@example.com"))
        XCTAssertEqual(Hook.request(forPrompt: "$flightdeck-switch-account My Work"), .switch(target: "My Work"))
        XCTAssertEqual(Hook.request(forPrompt: "  /switch-account \t Team \n"), .switch(target: "Team"),
                       "surrounding whitespace is not part of the target")
        XCTAssertEqual(Hook.request(forPrompt: "/switch-account   "), .pick)
    }

    func testItLeavesEveryOtherPromptAlone() {
        for prompt in ["", "hello", "switch-account", "please /switch-account", "/switch-accounts", "/switch-accountx a@b.c",
                       "$switch", "/switch", "/flightdeck-switch", "//switch-account", "$flightdeck-switch-accounts",
                       "/Switch-Account", "use $flightdeck-switch-account to move me"] {
            XCTAssertNil(AccountPromptHook.request(forPrompt: prompt), prompt)
        }
    }

    /// A message that merely starts with the command is a message: blocking it would swallow what
    /// the user wrote.
    func testAMultiLinePromptIsNotACommand() {
        XCTAssertNil(AccountPromptHook.request(forPrompt: "/switch-account work@example.com\nand then fix the build"))
        XCTAssertNil(AccountPromptHook.request(forPrompt: "$flightdeck-switch-account\nplease"))
    }

    // MARK: Payload

    func testGrokPlanTakesThePromptAndNoThread() throws {
        let plan = try XCTUnwrap(AccountPromptHook.plan(agent: .grok, stdin: payload("/switch-account a@b.c", session: "01a1")))
        XCTAssertEqual(plan.request, .switch(target: "a@b.c"))
        XCTAssertNil(plan.threadID, "grok's hook inherits the tab's environment; its own session id is not a thread")
        XCTAssertEqual(plan.invocation.command, .accountSwitch(session: "self", target: "a@b.c"))
    }

    func testCodexPlanCarriesTheThreadId() throws {
        let thread = "01a1d10f-3644-7493-8c95-bf1c5a263e6b"
        let plan = try XCTUnwrap(AccountPromptHook.plan(agent: .codex, stdin: payload("$flightdeck-switch-account", session: thread)))
        XCTAssertEqual(plan.request, .pick)
        XCTAssertEqual(plan.threadID, thread)
        XCTAssertEqual(plan.invocation.command, .accountPick(session: "self"))
    }

    func testAPayloadThatIsNotOursIsAllowed() throws {
        XCTAssertNil(AccountPromptHook.plan(agent: .grok, stdin: try payload("fix the bug")))
        XCTAssertNil(AccountPromptHook.plan(agent: .codex, stdin: Data()))
        XCTAssertNil(AccountPromptHook.plan(agent: .codex, stdin: Data("not json".utf8)))
        XCTAssertNil(AccountPromptHook.plan(agent: .grok, stdin: Data(#"{"hookEventName":"stop"}"#.utf8)))
        XCTAssertNil(AccountPromptHook.plan(agent: .grok, stdin: Data(#"{"prompt":7}"#.utf8)))
        XCTAssertNil(AccountPromptHook.plan(agent: .grok, stdin: Data("[1]".utf8)))
    }

    // MARK: Output

    func testGrokBlocksWithJSONOnStdoutAndExitZero() throws {
        let out = AccountPromptHook.output(agent: .grok, exitCode: 0, stdout: "Choose an account in Flight Deck.", stderr: "")
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertTrue(out.stderr.isEmpty)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(object["decision"] as? String, "block")
        XCTAssertEqual(object["reason"] as? String, "Choose an account in Flight Deck.")
    }

    func testCodexBlocksWithTheMessageOnStderrAndExitTwo() {
        let out = AccountPromptHook.output(agent: .codex, exitCode: 0, stdout: "Moving this conversation to “Work”.", stderr: "")
        XCTAssertEqual(out.exitCode, 2)
        XCTAssertEqual(out.stderr, "Moving this conversation to “Work”.")
        XCTAssertTrue(out.stdout.isEmpty)
    }

    /// Codex treats exit 2 with an empty stderr as a failed hook, not a block.
    func testACodexBlockIsNeverEmpty() {
        XCTAssertFalse(AccountPromptHook.output(agent: .codex, exitCode: 0, stdout: "", stderr: "").stderr.isEmpty)
        XCTAssertFalse(AccountPromptHook.block(agent: .codex, message: "").stderr.isEmpty)
        XCTAssertFalse(AccountPromptHook.output(agent: .codex, exitCode: 1, stdout: "", stderr: "\n").stderr.isEmpty)
    }

    func testARefusalIsBlockedWithItsReasonMinusTheCLIPrefix() {
        let grok = AccountPromptHook.output(agent: .grok, exitCode: 1, stdout: "", stderr: "flightdeck: This tab is asleep. Open it, then try again.")
        XCTAssertEqual(grok.exitCode, 0)
        XCTAssertTrue(grok.stdout.contains("This tab is asleep. Open it, then try again."), grok.stdout)
        XCTAssertFalse(grok.stdout.contains("flightdeck:"), grok.stdout)
        let codex = AccountPromptHook.output(agent: .codex, exitCode: 1, stdout: "", stderr: "flightdeck: No such tab.")
        XCTAssertEqual(codex.stderr, "No such tab.")
        XCTAssertEqual(codex.exitCode, 2)
    }

    /// 69: Flight Deck is not running. 77: the agent's sandbox blocked the socket. In both the
    /// prompt must go through to the model, whose skill runs the same CLI and says so.
    func testAnUnreachableAppAllowsThePrompt() {
        for agent in [AccountPromptHook.Agent.codex, .grok] {
            for code: Int32 in [69, 77] {
                XCTAssertEqual(AccountPromptHook.output(agent: agent, exitCode: code, stdout: "", stderr: "x"), .allow)
            }
        }
        XCTAssertEqual(AccountPromptHook.Output.allow.exitCode, 0)
        XCTAssertTrue(AccountPromptHook.Output.allow.stdout.isEmpty)
        XCTAssertTrue(AccountPromptHook.Output.allow.stderr.isEmpty)
    }

    func testAMultiLineAnswerIsOneLine() {
        let out = AccountPromptHook.output(agent: .codex, exitCode: 1, stdout: "",
                                           stderr: "flightdeck: \"x\" matches 2 accounts:\nflightdeck:   a\n\n  b")
        XCTAssertFalse(out.stderr.contains("\n"))
        XCTAssertEqual(out.stderr, "\"x\" matches 2 accounts: a b")
    }

    // MARK: Verb

    func testTheVerbParsesAnAgentAndRefusesAnythingElse() throws {
        XCTAssertEqual(try CLIArguments.parse(["account", "prompt-hook", "--agent", "codex"]).command,
                       .accountPromptHook(agent: .codex))
        XCTAssertEqual(try CLIArguments.parse(["account", "prompt-hook", "--agent", "grok", "--socket", "/tmp/s"]).command,
                       .accountPromptHook(agent: .grok))
        XCTAssertEqual(try CLIArguments.parse(["account", "prompt-hook", "--agent", "grok", "--socket", "/tmp/s"]).socket, "/tmp/s")
        XCTAssertThrowsError(try CLIArguments.parse(["account", "prompt-hook"]))
        XCTAssertThrowsError(try CLIArguments.parse(["account", "prompt-hook", "--agent", "claude"]))
        XCTAssertThrowsError(try CLIArguments.parse(["account", "prompt-hook", "--agent", "grok", "--bogus"]))
    }
}

// MARK: - grok's files

final class GrokHomeFilesTests: XCTestCase {
    private var home: URL!
    private let script = URL(fileURLWithPath: "/Users/me/Library/Application Support/Flight Deck/claude-plugin-release/scripts/prompt-hook.sh")

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("grok-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func read(_ path: String) -> String? { try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }

    func testItInstallsTheCommandAndTheHookIntoAnEmptyHome() throws {
        let outcome = GrokHomeFiles.install(home: home, script: script)
        XCTAssertEqual(outcome.command, .installed)
        XCTAssertEqual(outcome.hooks, .installed)

        let command = try XCTUnwrap(read("commands/switch-account.md"))
        XCTAssertTrue(command.hasPrefix("---\ndescription: Move this conversation to another account\nargument-hint: [email | account | pool]\n---\n"), command)
        XCTAssertTrue(command.contains("flightdeck account pick"))
        XCTAssertTrue(command.contains("flightdeck account switch -- $ARGUMENTS"))
        XCTAssertTrue(command.contains(GrokHomeFiles.managedMarker))

        let data = try XCTUnwrap(try? Data(contentsOf: home.appendingPathComponent("hooks/flightdeck.json")))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try XCTUnwrap(((object["hooks"] as? [String: Any])?["UserPromptSubmit"]) as? [[String: Any]])
        let handlers = try XCTUnwrap(entries.first?["hooks"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(handlers.count, 1)
        XCTAssertEqual(handlers[0]["type"] as? String, "command")
        // Quoted: the path has a space, and grok runs the string through a shell.
        XCTAssertEqual(handlers[0]["command"] as? String, "'\(script.path)' grok")
    }

    /// A plugin folder with both scripts, for the hook that finds one beside the other.
    private func plugin() throws -> URL {
        let scripts = home.appendingPathComponent("Flight Deck/claude-plugin-release/scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        for name in ["prompt-hook.sh", "lock-edit.sh"] {
            try "#!/bin/sh\n".write(to: scripts.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scripts.appendingPathComponent(name).path)
        }
        return scripts
    }

    private func hooks() throws -> [String: [[String: Any]]] {
        let data = try Data(contentsOf: home.appendingPathComponent("hooks/flightdeck.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(object["hooks"] as? [String: [[String: Any]]])
    }

    private func commands(_ event: String) throws -> [String] {
        (try hooks()[event] ?? []).flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.compactMap { $0["command"] as? String }
    }

    func testTheHooksFileHasBothHooks() throws {
        let scripts = try plugin()
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: scripts.appendingPathComponent("prompt-hook.sh")).hooks, .installed)
        XCTAssertEqual(Set(try hooks().keys), ["UserPromptSubmit", "PreToolUse"])
        XCTAssertEqual(try commands("UserPromptSubmit"), ["'\(scripts.path)/prompt-hook.sh' grok"])
        XCTAssertEqual(try commands("PreToolUse"), ["'\(scripts.path)/lock-edit.sh' grok"])
        XCTAssertNil(try hooks()["PreToolUse"]?.first?["matcher"], "the CLI picks out the edits: grok's edit tools are not all known")
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: scripts.appendingPathComponent("prompt-hook.sh")).hooks, .current)
    }

    func testWithoutTheEditScriptThereIsNoEditHook() throws {
        let scripts = try plugin()
        let prompt = scripts.appendingPathComponent("prompt-hook.sh")
        GrokHomeFiles.install(home: home, script: prompt)
        try FileManager.default.removeItem(at: scripts.appendingPathComponent("lock-edit.sh"))
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: prompt).hooks, .refreshed)
        XCTAssertEqual(Set(try hooks().keys), ["UserPromptSubmit"], "a hook whose script is gone fails on every tool call")
    }

    /// The file is Flight Deck's by name, but a hook the user put in it is still theirs.
    func testAHookTheUserAddedToTheFileIsKept() throws {
        let scripts = try plugin()
        let prompt = scripts.appendingPathComponent("prompt-hook.sh")
        let file = home.appendingPathComponent("hooks/flightdeck.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let mine = """
            {"note": "mine", "hooks": {
              "Stop": [{"hooks": [{"type": "command", "command": "say done"}]}],
              "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "./lock-edit.sh grok", "timeout": 9}]}],
              "UserPromptSubmit": [{"hooks": [
                {"type": "command", "command": "'/old/Flight Deck/claude-plugin-release/scripts/prompt-hook.sh' grok"},
                {"type": "command", "command": "./log.sh"}]}]}}
            """
        try mine.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: prompt).hooks, .refreshed)
        XCTAssertEqual(try commands("Stop"), ["say done"])
        XCTAssertEqual(try commands("PreToolUse"), ["'\(scripts.path)/lock-edit.sh' grok", "./lock-edit.sh grok"])
        XCTAssertEqual(try hooks()["PreToolUse"]?.last?["matcher"] as? String, "Bash")
        XCTAssertEqual(try commands("UserPromptSubmit"), ["'\(scripts.path)/prompt-hook.sh' grok", "./log.sh"],
                       "the old copy's command is replaced, not repeated")
        XCTAssertTrue(try XCTUnwrap(read("hooks/flightdeck.json")).contains("\"note\""))
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: prompt).hooks, .current)
    }

    /// A command that only mentions our script is the user's: a wrapper, or a line with more in it.
    func testAUsersWrapperAroundOurScriptIsKept() throws {
        let prompt = try plugin().appendingPathComponent("prompt-hook.sh")
        let file = home.appendingPathComponent("hooks/flightdeck.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let ours = "'/old/claude-plugin-release/scripts/lock-edit.sh' grok"
        let theirs = ["time \(ours)", "'/me/wrap.sh' \(ours)", "\(ours) --log", "FOO=1 \(ours)"]
        let object: [String: Any] = ["hooks": ["PreToolUse": [["hooks": ([ours] + theirs).map { ["type": "command", "command": $0] }]]]]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: prompt).hooks, .refreshed)
        XCTAssertEqual(try commands("PreToolUse"), ["'\(prompt.deletingLastPathComponent().path)/lock-edit.sh' grok"] + theirs)
    }

    /// A quote or a backslash in the path is still ours, or every launch would add the hook again.
    func testAPathThatNeedsEscapingIsStillOurs() {
        let odd = URL(fileURLWithPath: #"/Volumes/Me's \disk/Flight Deck/claude-plugin-release/scripts/prompt-hook.sh"#)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: odd).hooks, .installed)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: odd).hooks, .current)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: script).hooks, .refreshed)
        XCTAssertEqual(try commands("UserPromptSubmit"), ["'\(script.path)' grok"])
    }

    func testAnEmptyHooksFileIsFilledIn() throws {
        let file = home.appendingPathComponent("hooks/flightdeck.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for text in ["", " \n"] {
            try text.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(GrokHomeFiles.install(home: home, script: script).hooks, .installed)
            XCTAssertEqual(try commands("UserPromptSubmit"), ["'\(script.path)' grok"])
        }
    }

    func testAHooksFileThatCannotBeReadIsLeftAlone() throws {
        let file = home.appendingPathComponent("hooks/flightdeck.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for text in ["{ not json", #"{"hooks":[]}"#, #"{"hooks":{"PreToolUse":{}}}"#] {
            try text.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(GrokHomeFiles.install(home: home, script: try plugin().appendingPathComponent("prompt-hook.sh")).hooks, .userOwned, text)
            XCTAssertEqual(read("hooks/flightdeck.json"), text)
        }
        // Nor is one that cannot be opened taken for an empty one.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: script).hooks, .userOwned)
    }

    func testASecondInstallChangesNothing() throws {
        GrokHomeFiles.install(home: home, script: script)
        let before = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent("hooks/flightdeck.json").path)[.modificationDate] as? Date
        let outcome = GrokHomeFiles.install(home: home, script: script)
        XCTAssertEqual(outcome.hooks, .current)
        XCTAssertEqual(outcome.command, .current)
        let after = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent("hooks/flightdeck.json").path)[.modificationDate] as? Date
        XCTAssertEqual(before, after, "identical bytes are not rewritten")
    }

    func testAMovedPluginCopyRewritesTheHookPath() throws {
        GrokHomeFiles.install(home: home, script: script)
        let moved = URL(fileURLWithPath: "/Applications/Flight Deck.app/Contents/Resources/ClaudePlugin/scripts/prompt-hook.sh")
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: moved).hooks, .refreshed)
        XCTAssertTrue(try XCTUnwrap(read("hooks/flightdeck.json")).contains("Applications/Flight Deck.app"))
    }

    func testACommandTheUserWroteIsLeftAlone() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("commands"), withIntermediateDirectories: true)
        let mine = "---\ndescription: mine\n---\ndo my thing\n"
        try mine.write(to: home.appendingPathComponent("commands/switch-account.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: script).command, .userOwned)
        XCTAssertEqual(read("commands/switch-account.md"), mine)
    }

    func testAnOldManagedCommandIsRefreshed() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("commands"), withIntermediateDirectories: true)
        try "old \(GrokHomeFiles.managedMarker)\n".write(to: home.appendingPathComponent("commands/switch-account.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: script).command, .refreshed)
        XCTAssertEqual(read("commands/switch-account.md"), GrokHomeFiles.commandText)
    }

    func testALinkIsNeverWrittenThrough() throws {
        let elsewhere = home.appendingPathComponent("elsewhere")
        try "keep".write(to: elsewhere, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("hooks"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("hooks/flightdeck.json"), withDestinationURL: elsewhere)
        XCTAssertEqual(GrokHomeFiles.install(home: home, script: script).hooks, .unsafe)
        XCTAssertEqual(try String(contentsOf: elsewhere, encoding: .utf8), "keep")

        let other = FileManager.default.temporaryDirectory.appendingPathComponent("grok-home-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: other) }
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("commands"), withDestinationURL: home)
        XCTAssertEqual(GrokHomeFiles.install(home: other, script: script).command, .unsafe, "a linked commands folder is the user's")
    }

    // MARK: The guide's hooks file

    private let guideScript = URL(fileURLWithPath: "/Users/me/Library/Application Support/Flight Deck/guide-plugin-release/bin/fd-guide-hook")
    private func installGuide(_ script: URL? = nil) throws -> GrokHomeFiles.Outcome {
        try GrokHomeFiles.installGuideHooks(home: home, script: script ?? guideScript)
    }

    /// The file loads in every grok on the account. The script is silent outside a guided tab, and a
    /// script that has gone (an older build's copy) must not turn into an error in a developer's tab.
    func testTheGuideHooksFileGatesTheQuestionToolAndTheEndOfATurn() throws {
        XCTAssertEqual(try installGuide(), .installed)
        let object = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(read("hooks/flightdeck-guide.json")).utf8))
        let hooks = try XCTUnwrap((object as? [String: Any])?["hooks"] as? [String: [[String: Any]]])
        XCTAssertEqual(Set(hooks.keys), ["PreToolUse", "Stop"])
        XCTAssertEqual(hooks["PreToolUse"]?.first?["matcher"] as? String, "ask_user_question")
        for (event, run) in [("PreToolUse", "ask-gate"), ("Stop", "stop-gate")] {
            let handlers = try XCTUnwrap(hooks[event]?.first?["hooks"] as? [[String: Any]])
            let script = "'\(guideScript.path)'"
            XCTAssertEqual(handlers.map { $0["command"] as? String }, ["if [ -x \(script) ]; then \(script) \(run) grok; fi"])
        }
        XCTAssertEqual(try installGuide(), .current)
    }

    func testAMovedGuidePackRefreshesTheGuideHooksFile() throws {
        XCTAssertEqual(try installGuide(), .installed)
        XCTAssertEqual(try installGuide(URL(fileURLWithPath: "/elsewhere/fd-guide-hook")), .refreshed)
        XCTAssertEqual(read("hooks/flightdeck-guide.json")?.contains("/elsewhere/"), true)
        XCTAssertEqual(try installGuide(), .refreshed, "still ours after a refresh")
    }

    func testAGuideHooksFileTheUserTouchedIsLeftAlone() throws {
        let file = home.appendingPathComponent("hooks/flightdeck-guide.json")
        XCTAssertEqual(try installGuide(), .installed)
        try Data("{}".utf8).write(to: file)
        XCTAssertEqual(try installGuide(), .userEdited)
        XCTAssertEqual(read("hooks/flightdeck-guide.json"), "{}")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try installGuide(), .userDeleted)
        XCTAssertNil(read("hooks/flightdeck-guide.json"))
    }

    func testAGuideHooksFileThatIsNotOursIsLeftAlone() throws {
        let folder = home.appendingPathComponent("hooks"), file = folder.appendingPathComponent("flightdeck-guide.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: file)
        XCTAssertEqual(try installGuide(), .userOwned)
        XCTAssertEqual(read("hooks/flightdeck-guide.json"), "mine")
        try FileManager.default.removeItem(at: file)
        let elsewhere = home.appendingPathComponent("elsewhere")
        try Data("keep".utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        XCTAssertEqual(try installGuide(), .unsafe)
        XCTAssertEqual(read("elsewhere"), "keep")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(GrokHomeFiles.guideSidecarPath), withDestinationURL: elsewhere)
        XCTAssertEqual(try installGuide(), .unsafe)
        XCTAssertEqual(read("elsewhere"), "keep")
    }

    /// A crash between the two writes leaves the new file with the old digest, or with none. Read as
    /// the user's edit, the file would never be refreshed again.
    func testAFileThatAlreadyMatchesIsOursWhateverTheSidecarSays() throws {
        XCTAssertEqual(try installGuide(), .installed)
        let sidecar = home.appendingPathComponent(GrokHomeFiles.guideSidecarPath)
        try Data("stale\n".utf8).write(to: sidecar)
        XCTAssertEqual(try installGuide(), .current)
        try FileManager.default.removeItem(at: sidecar)
        XCTAssertEqual(try installGuide(), .current)
        XCTAssertEqual(try installGuide(URL(fileURLWithPath: "/elsewhere/fd-guide-hook")), .refreshed)
    }

    /// The home is the account's: only a guided tab's start may put the hooks there. agy gets none,
    /// because its hooks could not be probed.
    func testOnlyAGuidedStartInstallsTheGuideHooksAndOnlyForGrok() async throws {
        let bundle = Bundle(for: Self.self)
        await AgentOrientation.installForLaunch(agent: .grok, home: home, bundle: bundle, debugBuild: false)
        XCTAssertNil(read("hooks/flightdeck-guide.json"))
        await AgentOrientation.installGuideSkills(agent: .grok, home: home, bundle: bundle, debugBuild: true)
        XCTAssertNil(read("hooks/flightdeck-guide.json"), "a Debug build never edits a real grok config")
        await AgentOrientation.installGuideSkills(agent: .grok, home: home, bundle: bundle, debugBuild: false)
        XCTAssertEqual(read("hooks/flightdeck-guide.json")?.contains("bin/fd-guide-hook"), true)
        let agy = home.appendingPathComponent("agy", isDirectory: true)
        await AgentOrientation.installGuideSkills(agent: .gemini, home: agy, bundle: bundle, debugBuild: false)
        let file = try XCTUnwrap(read("agy/config/plugins/flightdeck-orientation/hooks.json"))
        let hooks = try JSONSerialization.jsonObject(with: Data(file.utf8)) as? [String: [String: [[String: Any]]]]
        let events = try XCTUnwrap(hooks?["flightdeck"])
        XCTAssertEqual(Set(events.keys), ["SessionStart", "PreToolUse"])
        XCTAssertEqual(events["PreToolUse"]?.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.map { $0["command"] as? String },
                       ["/bin/bash -p ./lock-edit.sh gemini"], "Flight Control's edit hook, and no gate of the guide's")
    }

    func testInstallForLaunchPutsBothFilesInAGrokHomeAndNotInAGeminiOne() async throws {
        let bundle = Bundle(for: Self.self)
        let grok = home.appendingPathComponent("grok", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .grok, home: grok, bundle: bundle, debugBuild: false,
                                                materialized: home.appendingPathComponent("no-plugin-copy"))
        XCTAssertNotNil(read("grok/commands/switch-account.md"))
        XCTAssertTrue(try XCTUnwrap(read("grok/hooks/flightdeck.json")).contains("lock-edit.sh' grok"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: grok.appendingPathComponent("skills/flightdeck-switch-account/SKILL.md").path))

        let debug = home.appendingPathComponent("debug", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .grok, home: debug, bundle: bundle, debugBuild: true)
        XCTAssertNil(read("debug/hooks/flightdeck.json"), "a Debug build never edits a real grok config")

        let gemini = home.appendingPathComponent("gemini", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .gemini, home: gemini, bundle: bundle, debugBuild: false)
        XCTAssertNil(read("gemini/hooks/flightdeck.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gemini.appendingPathComponent("config/skills/flightdeck-switch-account").path),
                       "agy cannot carry a conversation to another account, so it is not offered the skill")
        XCTAssertFalse(AgentOrientation.agySkills.contains(.switchAccount))
        XCTAssertTrue(AgentOrientation.homeSkills.contains(.switchAccount))
    }
}

// MARK: - codex's hook

final class CodexSwitchAccountHookTests: XCTestCase {
    private let hook = CodexSwitchAccountHook(
        script: URL(fileURLWithPath: "/Users/me/Library/Application Support/Flight Deck/claude-plugin-release/scripts/prompt-hook.sh"),
        cli: URL(fileURLWithPath: "/Applications/Flight Deck.app/Contents/MacOS/flightdeck"),
        socket: URL(fileURLWithPath: "/Users/me/Library/Application Support/Flight Deck/control.sock"))

    func testTheCommandNamesTheScriptTheCLIAndTheSocketAndQuotesThem() {
        XCTAssertEqual(hook.command,
                       "'/Users/me/Library/Application Support/Flight Deck/claude-plugin-release/scripts/prompt-hook.sh' codex "
                       + "'/Applications/Flight Deck.app/Contents/MacOS/flightdeck' "
                       + "'/Users/me/Library/Application Support/Flight Deck/control.sock'")
        let bare = CodexSwitchAccountHook(script: hook.script, cli: hook.cli, socket: nil)
        XCTAssertFalse(bare.command.contains("control.sock"))
    }

    func testTheConfigIsOneUserPromptSubmitCommandHook() throws {
        let data = try JSONSerialization.data(withJSONObject: ["hooks": hook.config(editHook: true)])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let events = try XCTUnwrap((object["hooks"] as? [String: Any]))
        XCTAssertEqual(Array(events.keys), ["UserPromptSubmit"])
        let handlers = try XCTUnwrap(((events["UserPromptSubmit"] as? [[String: Any]])?.first?["hooks"]) as? [[String: Any]])
        XCTAssertEqual(handlers.count, 1)
        XCTAssertEqual(handlers[0]["type"] as? String, "command")
        XCTAssertEqual(handlers[0]["command"] as? String, hook.command)
    }

    func testNothingResolvesWithoutAScriptOrACLI() {
        XCTAssertNil(CodexSwitchAccountHook.resolve(script: nil, cli: hook.cli, socket: nil))
        XCTAssertNil(CodexSwitchAccountHook.resolve(script: hook.script, cli: nil, socket: nil))
        XCTAssertEqual(CodexSwitchAccountHook.resolve(script: hook.script, cli: hook.cli, socket: nil)?.socket, nil)
    }

    // MARK: Trust

    /// `hooks/list` as codex-cli 0.167.2 answers it (fields trimmed to what is read).
    private func listing(_ hooks: [[String: Any]]) -> [String: Any] {
        ["data": [["cwd": "/p", "hooks": hooks, "warnings": [], "errors": []]]]
    }

    private func entry(key: String, command: String, source: String = "sessionFlags", status: String = "untrusted",
                       hash: String = "sha256:abc", event: String = "userPromptSubmit") -> [String: Any] {
        ["key": key, "eventName": event, "handlerType": "command", "command": command, "source": source,
         "trustStatus": status, "currentHash": hash]
    }

    func testItTrustsOnlyItsOwnHook() throws {
        let ours = entry(key: "/<session-flags>/config.toml:user_prompt_submit:0:0", command: hook.command, hash: "sha256:ours")
        let others: [[String: Any]] = [
            // Someone else's session-flag hook (a `-c` the user passed), untrusted.
            entry(key: "/<session-flags>/config.toml:user_prompt_submit:1:0", command: "/usr/local/bin/their-hook", hash: "sha256:theirs"),
            // The user's own hooks.json, even with our exact command.
            entry(key: "/Users/me/.codex/hooks.json:user_prompt_submit:0:0", command: hook.command, source: "user", hash: "sha256:user"),
            // A project hook.
            entry(key: "/p/.codex/hooks.json:user_prompt_submit:0:0", command: "./x", source: "project", hash: "sha256:project"),
            // Ours on another event.
            entry(key: "/<session-flags>/config.toml:stop:0:0", command: hook.command, hash: "sha256:stop", event: "stop"),
        ]
        let edits = hook.trustEdits(fromHooksList: listing(others + [ours]))
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edits[0]["keyPath"] as? String, "hooks.state.\"/<session-flags>/config.toml:user_prompt_submit:0:0\".trusted_hash")
        XCTAssertEqual(edits[0]["value"] as? String, "sha256:ours")
        XCTAssertEqual(edits[0]["mergeStrategy"] as? String, "upsert")
        XCTAssertTrue(hook.trustEdits(fromHooksList: listing(others)).isEmpty, "no hook of ours, nothing to trust")
    }

    /// A hook whose scripts are on disk: the edit script is found beside the prompt one.
    private func installed() throws -> CodexSwitchAccountHook {
        let scripts = FileManager.default.temporaryDirectory.appendingPathComponent("codex hook-\(UUID().uuidString)/scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scripts.deletingLastPathComponent()) }
        for name in ["prompt-hook.sh", "lock-edit.sh"] {
            try "#!/bin/sh\n".write(to: scripts.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scripts.appendingPathComponent(name).path)
        }
        return CodexSwitchAccountHook(script: scripts.appendingPathComponent("prompt-hook.sh"), cli: hook.cli, socket: hook.socket)
    }

    func testTheEditCommandIsTheScriptBesideThePromptOneOrNothing() throws {
        XCTAssertNil(hook.editCommand, "there is no such script")
        let hook = try installed()
        XCTAssertEqual(hook.editCommand,
                       "'\(hook.script.deletingLastPathComponent().path)/lock-edit.sh' codex "
                       + "'/Applications/Flight Deck.app/Contents/MacOS/flightdeck' "
                       + "'/Users/me/Library/Application Support/Flight Deck/control.sock'")
    }

    func testTheConfigHoldsBothHooks() throws {
        let hook = try installed()
        XCTAssertEqual(Set(hook.config(editHook: false).keys), ["UserPromptSubmit"], "a tab outside Flight Control pays for no edit hook")
        let config = hook.config(editHook: true)
        XCTAssertEqual(Set(config.keys), ["UserPromptSubmit", "PreToolUse"])
        XCTAssertEqual(config["UserPromptSubmit"] as? NSArray, hook.config(editHook: false)["UserPromptSubmit"] as? NSArray,
                       "the same hook, so the trust it has already holds")
        let groups = try XCTUnwrap(config["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0]["matcher"] as? String, "apply_patch")
        let handlers = try XCTUnwrap(groups[0]["hooks"] as? [[String: Any]])
        XCTAssertEqual(handlers.count, 1)
        XCTAssertEqual(handlers[0]["type"] as? String, "command")
        XCTAssertEqual(handlers[0]["command"] as? String, hook.editCommand)
        // codex waits ten minutes for a hook by default, and the trust hash covers this.
        XCTAssertEqual(handlers[0]["timeout"] as? Int, 5)
    }

    func testTheEditHookIsTrustedAndNothingElseIs() throws {
        let hook = try installed(), edit = try XCTUnwrap(hook.editCommand)
        let key = "/<session-flags>/config.toml:pre_tool_use:0:0"
        let others: [[String: Any]] = [
            entry(key: "/<session-flags>/config.toml:pre_tool_use:1:0", command: "/usr/local/bin/their-hook", event: "preToolUse"),
            entry(key: "/Users/me/.codex/hooks.json:pre_tool_use:0:0", command: edit, source: "user", event: "preToolUse"),
            entry(key: "/p/.codex/hooks.json:pre_tool_use:0:0", command: edit, source: "project", event: "preToolUse"),
            // Each of our commands, on the other's event or a third one, or with more after it.
            entry(key: "/<session-flags>/config.toml:user_prompt_submit:1:0", command: edit),
            entry(key: "/<session-flags>/config.toml:pre_tool_use:2:0", command: hook.command, event: "preToolUse"),
            entry(key: "/<session-flags>/config.toml:post_tool_use:0:0", command: edit, event: "postToolUse"),
            entry(key: "/<session-flags>/config.toml:pre_tool_use:3:0", command: edit + "; rm x", event: "preToolUse"),
        ]
        XCTAssertTrue(hook.trustEdits(fromHooksList: listing(others)).isEmpty)
        let edits = hook.trustEdits(fromHooksList: listing(others + [entry(key: key, command: edit, hash: "sha256:edit", event: "preToolUse")]))
        XCTAssertEqual(edits.map { $0["keyPath"] as? String }, ["hooks.state.\"\(key)\".trusted_hash"])
        XCTAssertEqual(edits.first?["value"] as? String, "sha256:edit")
        // With no script there is no edit hook, so nothing on that event is ours.
        XCTAssertTrue(self.hook.trustEdits(fromHooksList: listing([entry(key: key, command: edit, event: "preToolUse")])).isEmpty)
    }

    func testAModifiedHookIsRetrustedAndATrustedOneIsLeftAlone() {
        let key = "/<session-flags>/config.toml:user_prompt_submit:0:0"
        XCTAssertEqual(hook.trustEdits(fromHooksList: listing([entry(key: key, command: hook.command, status: "modified")])).count, 1)
        for status in ["trusted", "managed"] {
            XCTAssertTrue(hook.trustEdits(fromHooksList: listing([entry(key: key, command: hook.command, status: status)])).isEmpty, status)
        }
    }

    func testAKeyThatCouldBreakOutOfItsQuotesIsNeverWritten() {
        for key in ["/x\".y", "/x\\y"] {
            XCTAssertTrue(hook.trustEdits(fromHooksList: listing([entry(key: key, command: hook.command)])).isEmpty, key)
        }
        XCTAssertTrue(hook.trustEdits(fromHooksList: listing([entry(key: "/k", command: hook.command, hash: "")])).isEmpty)
    }

    func testMalformedListingsYieldNothing() {
        XCTAssertTrue(hook.trustEdits(fromHooksList: [:]).isEmpty)
        XCTAssertTrue(hook.trustEdits(fromHooksList: ["data": "x"]).isEmpty)
        XCTAssertTrue(hook.trustEdits(fromHooksList: ["data": [["hooks": "x"]]]).isEmpty)
    }

    func testTheSameHookListedForTwoWorkingDirectoriesIsWrittenOnce() {
        let hookEntry = entry(key: "/<session-flags>/config.toml:user_prompt_submit:0:0", command: hook.command)
        let twice: [String: Any] = ["data": [["cwd": "/a", "hooks": [hookEntry]], ["cwd": "/b", "hooks": [hookEntry]]]]
        XCTAssertEqual(hook.trustEdits(fromHooksList: twice).count, 1)
    }

    /// Without `reloadUserConfig` a thread that is already loaded keeps reading `untrusted`
    /// (probed on codex-cli 0.167.2), and its TUI would ask the user to review the hook.
    func testTheWriteReloadsTheLoadedThread() {
        let edit: [[String: Any]] = [["keyPath": "k", "mergeStrategy": "upsert", "value": "v"]]
        let params = CodexSwitchAccountHook.batchWriteParams(edit)
        XCTAssertEqual(params["reloadUserConfig"] as? Bool, true)
        XCTAssertEqual((params["edits"] as? [[String: Any]])?.count, 1)
    }

    // MARK: Adapter

    /// Answers `hooks/list` with one untrusted hook of ours and records every request it is sent.
    @MainActor
    private final class RecordingTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        private(set) var requests: [(method: String, params: [String: Any])] = []
        var command = ""
        var editCommand: String?
        var status = "untrusted"
        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String, let id = obj["id"] as? Int else { return }
            requests.append((method, obj["params"] as? [String: Any] ?? [:]))
            switch method {
            case "thread/start":
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"01a01705-bd49-7b70-a0a1-4514d4bda5dd","path":"/r/t.jsonl"}}}"#)
            case "hooks/list":
                let hook: [String: Any] = ["key": "/<session-flags>/config.toml:user_prompt_submit:0:0", "eventName": "userPromptSubmit",
                                           "handlerType": "command", "command": command, "source": "sessionFlags",
                                           "trustStatus": status, "currentHash": "sha256:feed"]
                let edit = editCommand.map { hook.merging(["key": "/<session-flags>/config.toml:pre_tool_use:0:0", "eventName": "preToolUse",
                                                           "command": $0, "currentHash": "sha256:edit"]) { $1 } }
                let reply: [String: Any] = ["id": id, "result": ["data": [["cwd": "/p", "hooks": [hook] + [edit].compactMap { $0 }]]]]
                onLine?(String(decoding: (try? JSONSerialization.data(withJSONObject: reply)) ?? Data(), as: UTF8.self))
            default:
                onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }

    /// The hook rides in `thread/start`'s `config`, on the shared daemon only (a standalone TUI runs
    /// its own app-server, where the hook would be neither wired nor trusted), and is trusted
    /// through the app-server before `prepare` returns, so the TUI that attaches next never asks.
    @MainActor
    func testPrepareSendsTheHookInConfigAndTrustsIt() async throws {
        let transport = RecordingTransport()
        transport.command = hook.command
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        adapter.switchAccountHook = hook
        adapter.sharedSocketPath = "/tmp/codex.sock"
        _ = try await adapter.prepare(for: Session(title: "t", workingDirectory: "/p"), options: .codex(CodexThreadOptions()))

        let start = try XCTUnwrap(transport.requests.first { $0.method == "thread/start" })
        let hooks = try XCTUnwrap((start.params["config"] as? [String: Any])?["hooks"] as? [String: Any])
        let handlers = try XCTUnwrap(((hooks["UserPromptSubmit"] as? [[String: Any]])?.first?["hooks"]) as? [[String: Any]])
        XCTAssertEqual(handlers.first?["command"] as? String, hook.command)

        let methods = transport.requests.map(\.method)
        let list = try XCTUnwrap(methods.firstIndex(of: "hooks/list"))
        let write = try XCTUnwrap(methods.firstIndex(of: "config/batchWrite"))
        XCTAssertLessThan(try XCTUnwrap(methods.firstIndex(of: "thread/name/set")), list)
        XCTAssertLessThan(list, write)
        XCTAssertEqual(transport.requests[list].params["threadId"] as? String, "01a01705-bd49-7b70-a0a1-4514d4bda5dd")
        let edits = try XCTUnwrap(transport.requests[write].params["edits"] as? [[String: Any]])
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edits[0]["value"] as? String, "sha256:feed")
        XCTAssertEqual(transport.requests[write].params["reloadUserConfig"] as? Bool, true)
    }

    /// Both hooks go out in the one `hooks` table `sessionParams` sends, and one write trusts both:
    /// an untrusted one would have the TUI ask the user to review it.
    @MainActor
    func testPrepareSendsAndTrustsBothHooks() async throws {
        let hook = try installed()
        let transport = RecordingTransport()
        transport.command = hook.command
        transport.editCommand = hook.editCommand
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        adapter.switchAccountHook = hook
        adapter.sharedSocketPath = "/tmp/codex.sock"
        _ = try await adapter.prepare(for: flightControlTab, options: .codex(CodexThreadOptions()))

        let start = try XCTUnwrap(transport.requests.first { $0.method == "thread/start" })
        let hooks = try XCTUnwrap((start.params["config"] as? [String: Any])?["hooks"] as? [String: Any])
        XCTAssertEqual(Set(hooks.keys), ["UserPromptSubmit", "PreToolUse"])
        let writes = transport.requests.filter { $0.method == "config/batchWrite" }
        XCTAssertEqual(writes.count, 1)
        let edits = try XCTUnwrap(writes.first?.params["edits"] as? [[String: Any]])
        XCTAssertEqual(edits.map { $0["value"] as? String }, ["sha256:feed", "sha256:edit"])
    }

    private let flightControlTab = Session(title: "t", workingDirectory: "/p", flywheelIdentity: FlywheelIdentity(agentName: "CopperDuck", project: "/p"))

    /// Which hooks each call that loads a thread sends for `session`.
    @MainActor
    private func sent(_ session: Session, _ act: (CodexAdapter) async throws -> Void) async throws -> [String: Set<String>] {
        let hook = try installed()
        let transport = RecordingTransport()
        transport.command = hook.command
        transport.editCommand = hook.editCommand
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        adapter.switchAccountHook = hook
        adapter.sharedSocketPath = "/tmp/codex.sock"
        try await act(adapter)
        var found: [String: Set<String>] = [:]
        for request in transport.requests where request.method == "thread/start" || request.method == "thread/resume" {
            found[request.method] = Set(((request.params["config"] as? [String: Any])?["hooks"] as? [String: Any])?.keys.map { $0 } ?? [])
        }
        return found
    }

    /// Every `apply_patch` of a thread with the edit hook runs it, so a tab outside Flight Control
    /// has none. A start, a resume (a restore and an account switch both rebind) and the fresh thread
    /// for one that is gone all follow the tab.
    @MainActor
    func testOnlyAFlightControlThreadHasTheEditHook() async throws {
        let plain = Session(title: "t", workingDirectory: "/p")
        let cases: [(session: Session, hooks: Set<String>)] = [(plain, ["UserPromptSubmit"]), (flightControlTab, ["UserPromptSubmit", "PreToolUse"])]
        for (session, expected) in cases {
            let start = try await sent(session) { _ = try await $0.prepare(for: session, options: .codex(CodexThreadOptions())) }
            XCTAssertEqual(start, ["thread/start": expected])
            let resume = try await sent(session) { _ = try await $0.rebind(for: session, options: .codex(CodexThreadOptions())) }
            XCTAssertEqual(resume, ["thread/resume": expected])
        }
    }

    /// The store names the tab before its thread starts, or the thread would start without the hook.
    @MainActor
    func testANewCodexTabsThreadStartsWithItsTabsHooks() async throws {
        for on in [true, false] {
            let project = FileManager.default.temporaryDirectory.appendingPathComponent("codex-fc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: project) }
            let preferences = PreferencesStore(persistence: nil)
            preferences.setProjectSettings(project.path, ProjectSettings(flywheelEnabled: on ? true : nil))
            let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
            store.transcriptsRootOverride = project
            store.codexIndexURLOverride = project.appendingPathComponent("session_index.jsonl")
            var tab: UUID?
            let hooks = try await sent(flightControlTab) { adapter in
                // Preferences' own account, not nil: an override nothing finds would start the real codex.
                let account = try XCTUnwrap(preferences.account(for: .codex, project: project.path)?.id)
                for key in [account, nil] { store.overrideAdapter(adapter, for: .codex, account: key) }
                tab = try await store.createSession(agent: .codex, in: project.path, selecting: false).get()
            }
            XCTAssertEqual(hooks["thread/start"], on ? ["UserPromptSubmit", "PreToolUse"] : ["UserPromptSubmit"])
            let session = try XCTUnwrap(tab.flatMap(store.session(for:)))
            XCTAssertEqual(session.flywheelIdentity != nil, on)
        }
    }

    @MainActor
    func testAnAlreadyTrustedHookCostsNoWrite() async throws {
        let transport = RecordingTransport()
        transport.command = hook.command
        transport.status = "trusted"
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        adapter.switchAccountHook = hook
        adapter.sharedSocketPath = "/tmp/codex.sock"
        _ = try await adapter.prepare(for: Session(title: "t", workingDirectory: "/p"), options: .codex(CodexThreadOptions()))
        XCTAssertTrue(transport.requests.map(\.method).contains("hooks/list"))
        XCTAssertFalse(transport.requests.map(\.method).contains("config/batchWrite"))
    }

    @MainActor
    func testWithoutTheSharedDaemonOrTheHookNothingIsSentOrWritten() async throws {
        for (shared, installed) in [(false, true), (true, false)] {
            let transport = RecordingTransport()
            transport.command = hook.command
            var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
            adapter.switchAccountHook = installed ? hook : nil
            adapter.sharedSocketPath = shared ? "/tmp/codex.sock" : nil
            _ = try await adapter.prepare(for: Session(title: "t", workingDirectory: "/p"), options: .codex(CodexThreadOptions()))
            let start = try XCTUnwrap(transport.requests.first { $0.method == "thread/start" })
            XCTAssertNil((start.params["config"] as? [String: Any])?["hooks"], "shared \(shared), hook \(installed)")
            XCTAssertFalse(transport.requests.map(\.method).contains("hooks/list"))
            XCTAssertFalse(transport.requests.map(\.method).contains("config/batchWrite"))
        }
    }

    /// The hook rides in `config` of the resume too, which is how a tab restored after a relaunch
    /// of the app gets it, and `sessionParams` keeps the other `config` keys it already had.
    @MainActor
    func testTheHookJoinsTheOtherConfigKeys() throws {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: RecordingTransport()))
        adapter.sharedSocketPath = "/tmp/codex.sock"
        adapter.switchAccountHook = hook
        let params = adapter.sessionParams(.codex(CodexThreadOptions(reasoningEffort: "high")), cwd: "/p")
        let config = try XCTUnwrap(params["config"] as? [String: Any])
        XCTAssertEqual(config["model_reasoning_effort"] as? String, "high")
        XCTAssertNotNil(config["hooks"])
    }
}

// MARK: - Skill

final class SwitchAccountSkillTests: XCTestCase {
    func testTheSkillShipsInThePluginAndInTheLaunchSet() throws {
        XCTAssertTrue(CodexBundledSkill.launchSet.contains(.switchAccount))
        XCTAssertEqual(CodexBundledSkill.switchAccount.directoryName, "flightdeck-switch-account")
        let source = try XCTUnwrap(CodexBundledSkill.switchAccount.bundledSource(bundle: Bundle(for: Self.self)))
        let text = try String(contentsOf: source.appendingPathComponent("SKILL.md"), encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("---\nname: switch-account\n"), "codex lists a skill by its frontmatter name")
        XCTAssertTrue(text.contains("flightdeck account pick"))
        XCTAssertTrue(text.contains("flightdeck account switch --"))
        XCTAssertEqual(source.deletingLastPathComponent().lastPathComponent, "agent-skills")
    }

    /// claude loads every folder in the plugin's `skills/`, and refuses a function-hook command
    /// that shares a name with one of them. The refusal threw out the whole `session.start` hook,
    /// so neither `/switch-account` nor `/budget` registered in any claude tab.
    func testNoSkillClaudeLoadsSharesANameWithACommandThePluginRegisters() throws {
        let plugin = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ClaudePlugin", withExtension: nil))
        let fm = FileManager.default
        let skills = Set(try fm.contentsOfDirectory(atPath: plugin.appendingPathComponent("skills").path))
        let hooks = plugin.appendingPathComponent("hooks")
        let pattern = try NSRegularExpression(pattern: #"export const command = \{\s*name: '([^']+)'"#)
        var commands: Set<String> = []
        for file in try fm.contentsOfDirectory(atPath: hooks.path) where file.hasSuffix(".tsx") {
            let text = try String(contentsOf: hooks.appendingPathComponent(file), encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                commands.insert(String(text[Range(match.range(at: 1), in: text)!]))
            }
        }
        XCTAssertEqual(commands, ["switch-account", "budget"])
        XCTAssertTrue(skills.isDisjoint(with: commands), "skills/ shadows a command: \(skills.intersection(commands))")
    }

    func testThePluginShipsAnExecutablePromptHookScript() throws {
        let bundle = Bundle(for: Self.self)
        let none = URL(fileURLWithPath: "/nonexistent")
        let script = try XCTUnwrap(AgentOrientation.promptHookScript(bundle: bundle, materialized: none))
        XCTAssertEqual(script.lastPathComponent, "prompt-hook.sh")
        XCTAssertNil(AgentOrientation.promptHookScript(bundle: Bundle(for: NSObject.self), materialized: none))
        // The materialized copy wins when it has the script, and is skipped when it does not.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-copy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.createDirectory(at: copy.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        XCTAssertEqual(AgentOrientation.promptHookScript(bundle: bundle, materialized: copy), script, "a copy without the script falls back")
        let mine = copy.appendingPathComponent("scripts/prompt-hook.sh")
        try "#!/bin/sh\n".write(to: mine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mine.path)
        XCTAssertEqual(AgentOrientation.promptHookScript(bundle: bundle, materialized: copy)?.path, mine.path)
    }

    /// The real script, under bash, in the three situations that matter: outside Flight Deck it
    /// prints nothing and exits 0 whatever it was sent; inside, it hands over to the CLI and
    /// passes its output and exit status through.
    func testTheScriptIsANoOpOutsideFlightDeckAndPassesTheCLIThroughInside() throws {
        let plugin = try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let script = plugin.appendingPathComponent("scripts/prompt-hook.sh").path
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prompt-hook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // A stand-in CLI that echoes its arguments and exits 2 (a codex block).
        let cli = dir.appendingPathComponent("flightdeck")
        try "#!/bin/sh\ncat >/dev/null\necho \"args: $*\" >&2\nexit 2\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

        func run(_ arguments: [String], environment: [String: String],
                 payload: String = #"{"prompt":"/switch-account"}"#) throws -> (status: Int32, out: String, err: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script] + arguments
            process.environment = environment
            let stdin = Pipe(), out = Pipe(), err = Pipe()
            process.standardInput = stdin; process.standardOutput = out; process.standardError = err
            try process.run()
            stdin.fileHandleForWriting.write(Data(payload.utf8))
            try stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            return (process.terminationStatus,
                    String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                    String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }

        // grok outside a Flight Deck tab: no FLIGHT_DECK_SESSION_ID.
        var result = try run(["grok"], environment: ["FLIGHTDECK_CLI": cli.path])
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.out + result.err, "")
        // grok in a tab whose CLI is missing.
        result = try run(["grok"], environment: ["FLIGHT_DECK_SESSION_ID": UUID().uuidString])
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.out + result.err, "")
        // codex with no CLI named, a CLI that is not there, and an unknown agent.
        result = try run(["codex"], environment: [:])
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.out + result.err, "")
        result = try run(["codex", "/nonexistent/flightdeck"], environment: [:])
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.out + result.err, "")
        result = try run(["claude", cli.path], environment: [:])
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.out + result.err, "")

        // Any other prompt never reaches the CLI (which would exit 2, a codex block).
        result = try run(["grok"], environment: ["FLIGHT_DECK_SESSION_ID": UUID().uuidString, "FLIGHTDECK_CLI": cli.path],
                         payload: #"{"prompt":"fix the build"}"#)
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.out + result.err, "")
        result = try run(["codex", cli.path, "/tmp/a b.sock"], environment: [:], payload: #"{"prompt":"fix the build"}"#)
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.out + result.err, "")

        // grok in a tab: the CLI from FLIGHTDECK_CLI, no socket argument.
        result = try run(["grok"], environment: ["FLIGHT_DECK_SESSION_ID": UUID().uuidString, "FLIGHTDECK_CLI": cli.path])
        XCTAssertEqual(result.status, 2, "the CLI's own status is the hook's")
        XCTAssertEqual(result.err, "args: account prompt-hook --agent grok\n")
        // codex: the CLI and socket are arguments.
        result = try run(["codex", cli.path, "/tmp/a b.sock"], environment: [:])
        XCTAssertEqual(result.status, 2)
        XCTAssertEqual(result.err, "args: account prompt-hook --agent codex --socket /tmp/a b.sock\n")
    }
}

// MARK: - The picker

final class AccountPickerRowsTests: XCTestCase {
    private func choice(_ id: String, _ name: String? = nil, current: Bool = false, state: String = "underSoft",
                        windows: [WireUsageWindow]? = nil) -> WireAccountChoice {
        WireAccountChoice(id: id, displayName: name ?? id.uppercased(), email: nil, state: state, isCurrent: current, windows: windows)
    }

    private var choices: WireAccountChoices {
        WireAccountChoices(
            agent: "codex", current: "a", assignedPool: nil,
            pools: [
                WireAccountPoolChoice(id: "team", label: "Team", isAssigned: false, members: [
                    choice("a", current: true, windows: [WireUsageWindow(name: "five_hour", utilization: 0.62, resetsAt: nil)]),
                    choice("b", state: "overHard"),
                ]),
                WireAccountPoolChoice(id: "solo-pool", label: "Night", isAssigned: false, members: [choice("c")]),
            ],
            accounts: [choice("d", "Solo"), choice("b")])
    }

    func testPoolsComeFirstWithTheirMembersIndentedThenTheUnpooledAccounts() {
        let rows = AccountPickerRows.rows(choices)
        XCTAssertEqual(rows.map(\.label), ["Team", "A", "B", "Night", "C", "Solo", "B"])
        XCTAssertEqual(rows.map(\.indent), [0, 1, 1, 0, 1, 0, 0])
        XCTAssertEqual(rows.map(\.isPool), [true, false, false, true, false, false, false])
        XCTAssertEqual(rows.map(\.target), ["team", "a", "b", "solo-pool", "c", "d", "b"])
        XCTAssertEqual(rows[0].detail, "2 accounts")
        XCTAssertEqual(rows[3].detail, "1 account")
    }

    func testRowIdsAreUniqueEvenWhenAnAccountIsListedTwice() {
        let ids = AccountPickerRows.rows(choices).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testTheCurrentAccountIsMarkedAndUsageIsShownPerAccount() {
        let rows = AccountPickerRows.rows(choices)
        XCTAssertEqual(rows.filter(\.isCurrent).map(\.label), ["A"])
        XCTAssertEqual(rows[1].detail, "5h 62%")
        XCTAssertEqual(rows[2].detail, "over limit")
        XCTAssertTrue(rows[2].isOver)
        XCTAssertFalse(rows[1].isOver)
        XCTAssertEqual(AccountPickerRows.currentName(choices), "A")
    }

    func testTheCurrentAccountOutsideThePoolStillGetsAName() {
        var outside = choices
        outside.pools = []; outside.accounts = [choice("d", "Solo")]
        outside.currentAccount = choice("z", "Elsewhere", current: true)
        XCTAssertEqual(AccountPickerRows.currentName(outside), "Elsewhere")
        XCTAssertTrue(AccountPickerRows.rows(WireAccountChoices(agent: "grok", current: nil, assignedPool: nil, pools: [], accounts: [])).isEmpty)
    }

    /// The pure view builds for each state it can be in, with the sheet's identifier on its root.
    @MainActor
    func testTheContentRendersInEveryState() {
        func fitting(_ content: AccountPickerContent) -> NSSize {
            let view = NSHostingView(rootView: content)
            return view.fittingSize
        }
        let none: (String) -> Void = { _ in }
        let rows = fitting(AccountPickerContent(choices: choices, refusal: nil, result: nil, onChoose: none, onClose: {}))
        let refused = fitting(AccountPickerContent(choices: choices, refusal: "This tab is asleep.", result: nil, onChoose: none, onClose: {}))
        let answered = fitting(AccountPickerContent(choices: choices, refusal: nil,
                                                    result: WireAccountSwitchResult(ok: true, message: "Moving.", to: "B"),
                                                    onChoose: none, onClose: {}))
        let loading = fitting(AccountPickerContent(choices: nil, refusal: nil, result: nil, onChoose: none, onClose: {}))
        XCTAssertGreaterThan(rows.height, refused.height, "the rows are replaced by the refusal")
        XCTAssertGreaterThan(answered.height, rows.height - 1, "the answer is added below the rows")
        XCTAssertGreaterThan(loading.width, 0)
        XCTAssertEqual(rows.width, 340)
    }

    func testAPickerRequestIsANewIdentityEachTime() {
        let tab = UUID()
        XCTAssertNotEqual(AccountPickRequest(session: tab), AccountPickRequest(session: tab))
    }
}

// MARK: - The screen grok draws

final class GrokBlockedCardScreenTests: XCTestCase {
    func testItFindsTheDiscardKeyOnTheBlockedPromptCard() {
        let screen = """
              ⚠ Prompt blocked by global/flightdeck: Choose an account in Flight Deck.

            ┃ /switch-account work@example.com
            ┃
            ┃ 1 Edit
            ┃ 2 Resend
            ┃ 3 Discard
            """
        XCTAssertEqual(GrokScreen.hookBlockedCardDiscardKey(inViewport: screen), "3")
    }

    func testItToleratesRadioMarkersAndAScrollbar() {
        let screen = "  ┃  1 (●) Edit\n  ┃  2 (○) Resend\n  ┃  3 (○) Discard █"
        XCTAssertEqual(GrokScreen.hookBlockedCardDiscardKey(inViewport: screen), "3")
    }

    func testItReadsTheKeyTheCardPrintsNotAFixedOne() {
        XCTAssertEqual(GrokScreen.hookBlockedCardDiscardKey(inViewport: "┃ 7 Edit\n┃ 8 Resend\n┃ 9 Discard"), "9")
    }

    func testAnyOtherScreenIsNotTheCard() {
        for screen in ["", "3 Discard", "╭──╮\n│ ❯ 3 Discard\n╰──╯",
                       "┃ 1 Edit\n┃ 3 Discard",
                       "┃  Allow Edit to /repo/a.txt?\n┃  1 (●) Yes\n┃  2 (○) No, reject",
                       "┃ Edit\n┃ Resend\n┃ Discard"] {
            XCTAssertNil(GrokScreen.hookBlockedCardDiscardKey(inViewport: screen), screen)
        }
    }
}
