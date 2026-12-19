import Foundation

/// One guide hook, named in no agent's dialect. `run` is the `fd-guide hook` subcommand.
public struct HookBinding: Codable, Equatable, Sendable {
    public enum Event: String, Codable, Sendable { case sessionStart, preToolUse, stop }
    public var event: Event
    /// `"question"` means the agent's question tools, and `"planMode"` those that ask to enter plan
    /// mode (`HookCodecs`). Nil means every tool.
    public var match: String?
    /// `"orientation"`, `"ask-gate"` or `"stop-gate"`.
    public var run: String

    public init(event: Event, match: String? = nil, run: String) {
        self.event = event
        self.match = match
        self.run = run
    }
}

/// The agent-neutral list of guide hooks (`Resources/GuidePlugin/hooks.manifest.json`) and its
/// translation into each agent's file. Why a manifest: every agent must run the same three gates.
/// Hand-writing each agent's hooks file let them drift, and a drifted agent asks questions the
/// others refuse.
public enum HooksManifest {
    public static func load(_ data: Data) throws -> [HookBinding] {
        try JSONDecoder().decode([HookBinding].self, from: data)
    }

    /// claude's `hooks.json` object for these bindings. `wrapper` is the command prefix; each
    /// command is `<wrapper> <run> claude`.
    public static func claudeHooks(_ bindings: [HookBinding], wrapper: String) -> [String: Any] {
        func names(_ tools: Set<String>) -> String { tools.sorted().joined(separator: "|") }
        var byEvent: [String: [[String: Any]]] = [:]
        for binding in bindings {
            let name: String
            switch binding.event {
            case .sessionStart: name = "SessionStart"
            case .preToolUse: name = "PreToolUse"
            case .stop: name = "Stop"
            }
            var group: [String: Any] = [
                "hooks": [["type": "command", "command": "\(wrapper) \(binding.run) claude"]],
            ]
            if let match = binding.match {
                group["matcher"] = switch match {
                case "question": names(HookCodecs.questionTools(for: .claude))
                case "planMode": names(HookCodecs.planModeTools(for: .claude))
                default: match
                }
            }
            byEvent[name, default: []].append(group)
        }
        return ["hooks": byEvent]
    }
}
