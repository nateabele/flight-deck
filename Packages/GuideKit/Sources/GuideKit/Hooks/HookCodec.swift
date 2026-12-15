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
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HookDecodeError() }
        var toolInput: String?
        if let ti = obj["tool_input"], JSONSerialization.isValidJSONObject(ti),
           let d = try? JSONSerialization.data(withJSONObject: ti, options: [.sortedKeys]) {
            toolInput = String(data: d, encoding: .utf8)
        }
        return HookInput(
            event: event,
            sessionID: obj["session_id"] as? String ?? "",
            cwd: obj["cwd"] as? String,
            toolName: obj["tool_name"] as? String,
            toolInputJSON: toolInput,
            lastAssistantMessage: obj["last_assistant_message"] as? String,
            transcriptPath: obj["transcript_path"] as? String,
            continuationAfterBlock: obj["stop_hook_active"] as? Bool ?? false)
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

public enum HookCodecs {
    /// Only agents whose hook payloads have been captured. claude now; Task 13 adds the others its
    /// probe proves. A codec guessed from docs would deny or block on a payload it misread.
    public static func codec(for agent: HookAgent) -> (any HookCodec)? {
        switch agent {
        case .claude: return ClaudeHookCodec()
        case .codex, .grok, .gemini, .opencode: return nil
        }
    }

    /// The tools that put a question to the person.
    public static func questionTools(for agent: HookAgent) -> Set<String> {
        switch agent {
        case .claude: return ["AskUserQuestion"]
        case .codex, .grok, .gemini, .opencode: return []
        }
    }
}
