import Foundation

public enum HookAgent: String, CaseIterable, Sendable { case claude, codex, grok, gemini, opencode }
public enum HookEvent: String, Sendable { case preToolUse, stop }

/// What a hook needs from an agent's payload, whatever that agent calls the fields.
public struct HookInput: Equatable, Sendable {
    public var event: HookEvent
    public var sessionID: String
    public var cwd: String?
    public var toolName: String?
    /// Raw JSON text of `tool_input`, so a codec need not model every tool's arguments.
    public var toolInputJSON: String?
    public var lastAssistantMessage: String?
    public var transcriptPath: String?
    /// claude's `stop_hook_active`: this stop follows a block. Gates use it to block once per turn.
    public var continuationAfterBlock: Bool

    public init(event: HookEvent, sessionID: String, cwd: String? = nil, toolName: String? = nil,
                toolInputJSON: String? = nil, lastAssistantMessage: String? = nil,
                transcriptPath: String? = nil, continuationAfterBlock: Bool = false) {
        self.event = event; self.sessionID = sessionID; self.cwd = cwd; self.toolName = toolName
        self.toolInputJSON = toolInputJSON; self.lastAssistantMessage = lastAssistantMessage
        self.transcriptPath = transcriptPath; self.continuationAfterBlock = continuationAfterBlock
    }
}

public enum HookDecision: Equatable, Sendable { case allow, deny(String), block(String) }

public struct HookDecodeError: Error, Equatable { public init() {} }

/// One agent's hook wire format. The gates see only `HookInput` and `HookDecision`.
public protocol HookCodec: Sendable {
    func decode(_ data: Data, event: HookEvent) throws -> HookInput
    func encode(_ decision: HookDecision, event: HookEvent) -> (stdout: Data, exitCode: Int32)
}

public struct ClaudeHookCodec: HookCodec {
    public init() {}

    public func decode(_ data: Data, event: HookEvent) throws -> HookInput {
        try Self.decode(data, event: event) { $0 }
    }

    /// `key` gives an agent's own spelling of a claude field name.
    static func decode(_ data: Data, event: HookEvent, key: (String) -> String) throws -> HookInput {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HookDecodeError() }
        func field(_ name: String) -> Any? { obj[key(name)] }
        var toolInput: String?
        if let ti = field("tool_input"), JSONSerialization.isValidJSONObject(ti),
           let d = try? JSONSerialization.data(withJSONObject: ti, options: [.sortedKeys]) {
            toolInput = String(data: d, encoding: .utf8)
        }
        return HookInput(
            event: event,
            sessionID: field("session_id") as? String ?? "",
            cwd: field("cwd") as? String,
            toolName: field("tool_name") as? String,
            toolInputJSON: toolInput,
            lastAssistantMessage: field("last_assistant_message") as? String,
            transcriptPath: field("transcript_path") as? String,
            continuationAfterBlock: field("stop_hook_active") as? Bool ?? false)
    }

    public func encode(_ decision: HookDecision, event: HookEvent) -> (stdout: Data, exitCode: Int32) {
        let object: [String: Any]
        switch decision {
        case .allow:
            return (Data(), 0)
        case .deny(let reason):
            object = ["hookSpecificOutput": [
                "hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": reason]]
        case .block(let reason):
            object = ["decision": "block", "reason": reason]
        }
        // Encoding a dictionary of strings cannot fail; if it somehow did, allowing beats a half-written answer.
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return (Data(), 0) }
        return (data, 0)
    }
}

/// grok takes claude's answers but writes its payload in camelCase. It repeats some fields in claude's
/// spelling, though not the two a Stop is judged by, so claude's codec would never block here and
/// would never see that it already had.
public struct GrokHookCodec: HookCodec {
    public init() {}

    public func decode(_ data: Data, event: HookEvent) throws -> HookInput {
        try ClaudeHookCodec.decode(data, event: event) { name in
            let words = name.split(separator: "_")
            return words.dropFirst().reduce(String(words[0])) { $0 + $1.capitalized }
        }
    }

    public func encode(_ decision: HookDecision, event: HookEvent) -> (stdout: Data, exitCode: Int32) {
        ClaudeHookCodec().encode(decision, event: event)
    }
}

public enum HookCodecs {
    /// Only agents that were seen to fire both hooks and obey the answers
    /// (`scripts/adapterprobe/hookprobe.py`). A codec guessed from docs would deny or block on a
    /// payload it misread. agy could not be probed, and OpenCode has no command hooks; see FOLLOWUPS.
    public static func codec(for agent: HookAgent) -> (any HookCodec)? {
        switch agent {
        case .claude, .codex: return ClaudeHookCodec()
        case .grok: return GrokHookCodec()
        case .gemini, .opencode: return nil
        }
    }

    /// The tools that put a question to the person.
    public static func questionTools(for agent: HookAgent) -> Set<String> {
        switch agent {
        case .claude: return ["AskUserQuestion"]
        // The probe's model called the second, which is the fixture. The first is what codex-cli 0.177.4
        // offers in plan mode (its binary names it, and its app-server asks the person with
        // `item/tool/requestUserInput`); a scripted call to it fired the same hook and was refused.
        case .codex: return ["request_user_input", "request_user_input_async"]
        case .grok: return ["ask_user_question"]
        case .gemini, .opencode: return []
        }
    }

    /// The tools with which the agent asks to plan first, and then puts a technical plan in front of the
    /// person. Only claude has one. No capture of codex holds any: its plan mode is the person's to turn on,
    /// and `update_plan` is a checklist that asks nobody. grok's only captured one, `exit_plan_mode`, leaves
    /// the mode, and leaving is not refused: a person may have turned it on.
    public static func planModeTools(for agent: HookAgent) -> Set<String> {
        agent == .claude ? ["EnterPlanMode"] : []
    }
}
