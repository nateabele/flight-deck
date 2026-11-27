import IntakeKit
import XCTest

/// Every sample below is a redacted capture from the live TUI probes of 2026-11-26 (claude
/// 2.1.332, codex 0.172.0, grok 1.0.77, agy 1.5.18, OpenCode 1.18.34); see the header of
/// `AgentSettingsParsers.swift`.
final class AgentSettingsParsersTests: XCTestCase {
    private func rows(_ reading: AgentSettingsReading?) -> [String] {
        (reading?.rows ?? []).map { "\($0.key)=\($0.value)|\($0.label)" }
    }

    // MARK: claude

    private let claudeFooters = [
        "  ⏵⏵ auto mode on (shift+tab to cycle) · ← for agents": "auto",
        "  ⏸ manual mode on · ? for shortcuts": "default",
        "  ⏵⏵ accept edits on (shift+tab to cycle)": "acceptEdits",
        "  ⏸ plan mode on (shift+tab to cycle) · esc to interrupt": "plan",
        "  ⏵⏵ bypass permissions on (shift+tab to cycle)": "bypassPermissions",
        "  ⏵⏵ don't ask on (shift+tab to cycle)": "dontAsk",
    ]

    func testClaudesFooterNamesEveryPermissionMode() {
        for (footer, mode) in claudeFooters {
            let screen = "╭──\n❯ \n────────\n\(footer)\n"
            XCTAssertEqual(ClaudeSettingsParser.screenMode(screen), mode, footer)
        }
    }

    func testAQuotedModeInTheConversationIsNotTheFooter() {
        XCTAssertNil(ClaudeSettingsParser.screenMode("⏺ I turned plan mode on for you.\n> ⏸ plan mode on\n"))
        XCTAssertNil(ClaudeSettingsParser.screenMode("no footer here\n"))
    }

    func testClaudesStatusFileGivesModelAndEffort() throws {
        let data = Data(#"{"v":1,"readAt":"2026-11-26T21:50:17Z","fp":"1","model":"claude-haiku-5-5","modelName":"Haiku 5.5","effort":"medium","fastMode":false}"#.utf8)
        let file = try XCTUnwrap(ClaudeSettingsParser.statusFile(data))
        let reading = ClaudeSettingsParser.reading(statusFile: file, screenMode: "plan", transcriptTail: nil)
        XCTAssertEqual(rows(reading), ["model=claude-haiku-5-5|Haiku 5.5", "effort=medium|Medium", "mode=plan|Plan"])
        // The mode came off the screen, which is live: no "as of".
        XCTAssertNil(reading?.readAt)
    }

    func testClaudeFallsBackToTheTranscriptForWhatTheScreenAndFileLack() {
        let tail = """
        {"type":"permission-mode","permissionMode":"acceptEdits","sessionId":"s"}
        {"type":"user","isSidechain":false,"message":{"role":"user","content":"x"},"timestamp":"2026-11-26T21:50:17.041Z","permissionMode":"auto"}
        {"type":"assistant","isSidechain":false,"message":{"model":"claude-haiku-5-5","role":"assistant"},"effort":"medium","timestamp":"2026-11-26T21:50:19.000Z"}
        {"type":"assistant","isSidechain":true,"message":{"model":"claude-opus-5-5","role":"assistant"},"effort":"max","timestamp":"2026-11-26T21:50:20.000Z"}
        """
        let reading = ClaudeSettingsParser.reading(statusFile: nil, screenMode: nil, transcriptTail: tail)
        XCTAssertEqual(rows(reading), ["model=claude-haiku-5-5|", "effort=medium|Medium", "mode=auto|Auto"])
        XCTAssertNotNil(reading?.readAt)
    }

    func testFastModeShowsOnlyWhenOn() throws {
        let data = Data(#"{"v":1,"readAt":"2026-11-26T21:50:17Z","model":"claude-opus-5-5","modelName":"Opus 5.5","effort":"high","fastMode":true}"#.utf8)
        let reading = ClaudeSettingsParser.reading(statusFile: ClaudeSettingsParser.statusFile(data), screenMode: nil, transcriptTail: nil)
        XCTAssertEqual(rows(reading).last, "fast=true|On")
    }

    // MARK: codex

    func testCodexReadsTheNewestSettingsRecord() {
        let tail = """
        {"timestamp":"2026-11-26T21:57:11.110Z","type":"turn_context","payload":{"approval_policy":"on-request","approvals_reviewer":"user","active_permission_profile":{"id":":workspace"},"model":"gpt-5.6-luna","effort":"low","sandbox_policy":{"type":"workspace-write"},"collaboration_mode":{"mode":"default","settings":{"reasoning_effort":"low"}}}}
        {"timestamp":"2026-11-26T21:58:15.009Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-5.6-luna","approval_policy":"never","approvals_reviewer":"user","active_permission_profile":{"id":":danger-full-access"},"reasoning_effort":"medium","collaboration_mode":{"mode":"plan","settings":{"reasoning_effort":"medium"}}}}}
        """
        let reading = CodexSettingsParser.reading(rolloutTail: tail)
        XCTAssertEqual(rows(reading), ["model=gpt-5.6-luna|", "effort=medium|Medium", "mode=plan|Plan",
                                       "sandbox=danger-full-access|Full access", "approvals=never|Never ask"])
    }

    func testCodexTurnContextSpellsEffortAndSandboxItsOwnWay() {
        let tail = #"{"timestamp":"2026-11-26T21:57:11.110Z","type":"turn_context","payload":{"approval_policy":"on-request","approvals_reviewer":"auto_review","model":"gpt-5.6-luna","effort":"low","sandbox_policy":{"type":"read-only"},"collaboration_mode":{"mode":"default"}}}"#
        XCTAssertEqual(rows(CodexSettingsParser.reading(rolloutTail: tail)),
                       ["model=gpt-5.6-luna|", "effort=low|Low", "mode=default|Default",
                        "sandbox=read-only|Read only", "approvals=on-request|Ask when needed · auto review"])
    }

    func testARolloutWithNoSettingsRecordReadsNothing() {
        XCTAssertNil(CodexSettingsParser.reading(rolloutTail: #"{"type":"event_msg","payload":{"type":"token_count"}}"#))
    }

    // MARK: grok

    func testGroksBorderNamesTheMode() {
        let border = { (suffix: String) in "  ╰──────── Grok 4.7 (high)\(suffix) ─╯  " }
        XCTAssertEqual(GrokSettingsParser.screenMode(border("")), "normal")
        XCTAssertEqual(GrokSettingsParser.screenMode(border(" · plan")), "plan")
        XCTAssertEqual(GrokSettingsParser.screenMode(border(" · auto-review")), "auto-review")
        XCTAssertEqual(GrokSettingsParser.screenMode("──── Grok 4.7 Fast (low) · always-approve ─╯"), "always-approve")
        XCTAssertNil(GrokSettingsParser.screenMode("just text\n"))
    }

    func testGrokReadsModelAndEffortFromItsSummary() {
        let summary = Data(#"{"current_model_id":"grok-4.7-build-fast","reasoning_effort":"low","updated_at":"2026-11-26T21:55:57.611868Z"}"#.utf8)
        XCTAssertEqual(rows(GrokSettingsParser.reading(summary: summary, screenMode: "plan", fileMode: nil)),
                       ["model=grok-4.7-build-fast|", "effort=low|Low", "mode=plan|Plan"])
    }

    func testGrokFilesHoldPlanAndAlwaysApproveButNotNormal() {
        let active = Data(#"{"state":"Active","awaiting_plan_approval":false}"#.utf8)
        let inactive = Data(#"{"state":"Inactive","awaiting_plan_approval":false}"#.utf8)
        let on = #"{"ts":"2026-11-26T21:51:59.648Z","type":"yolo_toggled","enabled":true}"#
        let off = on + "\n" + #"{"ts":"2026-11-26T21:52:02.376Z","type":"yolo_toggled","enabled":false}"#
        XCTAssertEqual(GrokSettingsParser.fileMode(planMode: active, eventsTail: nil), "plan")
        XCTAssertEqual(GrokSettingsParser.fileMode(planMode: inactive, eventsTail: on), "always-approve")
        XCTAssertNil(GrokSettingsParser.fileMode(planMode: inactive, eventsTail: off))
    }

    // MARK: gemini

    func testGeminisFooterNamesModeModelAndEffort() {
        let line = { (right: String) in "? for shortcuts                                        \(right)" }
        XCTAssertEqual(rows(GeminiSettingsParser.reading(viewport: line("auto · Gemini 3.8 Flash · low"), transcriptTail: nil)),
                       ["model=Gemini 3.8 Flash|", "effort=low|Low", "mode=auto|Auto"])
        XCTAssertEqual(rows(GeminiSettingsParser.reading(viewport: line("Gemini 3.8 Flash · medium"), transcriptTail: nil)),
                       ["model=Gemini 3.8 Flash|", "effort=medium|Medium", "mode=default|Request review"])
        XCTAssertEqual(GeminiSettingsParser.screen(line("accept-edits · Gemini 3.8 Flash · low"))?.mode, "accept-edits")
    }

    func testGeminiFallsBackToTheNewestReplysSlug() {
        let tail = """
        {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-11-26T21:51:45Z","model":"gemini-3.8-flash-low"}
        {"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-11-26T21:53:19Z","model":"gemini-3.8-flash-medium"}
        """
        XCTAssertEqual(rows(GeminiSettingsParser.reading(viewport: "nothing", transcriptTail: tail)),
                       ["model=gemini-3.8-flash-medium|", "effort=medium|Medium"])
    }

    // MARK: opencode

    private let openCodeScreen = """
      ┃                                                                                             $SANDBOX
      ┃  Reviewer auto · DeepSeek V4.1 Flash Free OpenCode · low                                    flight-deck/
      ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀    a5ff55dd/
       $SANDBOX 5.6K (3%ctrl+p           <path>
    """

    func testOpenCodesFooterNamesAgentAutoApproveModelAndVariant() {
        XCTAssertEqual(rows(OpenCodeSettingsParser.reading(viewport: openCodeScreen, session: nil)),
                       ["agent=reviewer|Reviewer", "model=DeepSeek V4.1 Flash Free OpenCode|", "effort=low|Low",
                        "autoApprove=true|On"])
        let build = openCodeScreen.replacingOccurrences(of: "Reviewer auto · DeepSeek V4.1 Flash Free OpenCode · low",
                                                        with: "Build · Big Pickle OpenCode")
        XCTAssertEqual(rows(OpenCodeSettingsParser.reading(viewport: build, session: nil)),
                       ["agent=build|Build", "model=Big Pickle OpenCode|", "autoApprove=false|Off"])
    }

    func testOpenCodeFallsBackToTheServersLastPrompt() {
        let body = Data(#"{"id":"ses_1","agent":"reviewer","model":{"id":"deepseek-v4.1-flash-free","providerID":"opencode","variant":"default"},"time":{"created":1795729761676,"updated":1795730360398}}"#.utf8)
        let reading = OpenCodeSettingsParser.reading(viewport: nil, session: body)
        XCTAssertEqual(rows(reading), ["agent=reviewer|Reviewer", "model=opencode/deepseek-v4.1-flash-free|"])
        XCTAssertEqual(reading?.readAt, Date(timeIntervalSince1970: 1795730360.398))
    }
}
