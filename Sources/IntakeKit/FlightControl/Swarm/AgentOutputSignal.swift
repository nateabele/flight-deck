import Foundation

/// One refused edit: the file, and the lock that refused it.
public struct GuardBlock: Codable, Equatable, Sendable {
    public var file: String
    public var pattern: String
    public var holder: String
    public var message: String
    public init(file: String, pattern: String, holder: String, message: String) {
        self.file = file; self.pattern = pattern; self.holder = holder; self.message = message
    }
}

/// An outside input the agent cannot go on without: `BLOCKED: need <kind>: <what>`, or an
/// `fd-blocked` block with a `need` object.
public struct NeedSignal: Codable, Equatable, Sendable {
    public var kind: NeedKind
    public var what: String
    public var probe: NeedProbe?
    public init(kind: NeedKind, what: String, probe: NeedProbe? = nil) { self.kind = kind; self.what = what; self.probe = probe }

    /// An unknown kind is an `approval`; an empty `what` is no need. A probe is kept only for a
    /// kind that takes one.
    static func make(kind: String, what: String, probe: NeedProbe?) -> NeedSignal? {
        let what = BlockerForm.oneLine(what)
        guard !what.isEmpty else { return nil }
        let kind = NeedKind(rawValue: normalized(kind)) ?? .approval
        return NeedSignal(kind: kind, what: what, probe: kind.takesProbe ? probe : nil)
    }

    /// `Sign-Off` and `sign_off` are `signoff`: lowercased, with `-` and `_` dropped.
    static func normalized(_ kind: String) -> String {
        kind.trimmingCharacters(in: .whitespaces).lowercased().filter { $0 != "-" && $0 != "_" }
    }

    /// The need in the text after `BLOCKED:`: `need <kind>: <what>`, any case.
    public static func parse(blocked rest: String) -> NeedSignal? {
        guard let match = rest.range(of: #"^need\s+([A-Za-z][A-Za-z_-]*)\s*:(.*)$"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let parts = rest[match].dropFirst(4).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return make(kind: String(parts[0]), what: String(parts[1]), probe: nil)
    }
}

public enum AgentOutputSignal: Equatable, Sendable {
    /// Flight Deck refused the agent's edit. From the file locks, never from a transcript.
    case guardBlock(GuardBlock)
    /// The text after `BLOCKED:` in a line the agent wrote (the task prompt asks for exactly that).
    case blocked(String)
    /// The text after `WAITING:`: the agent stopped until other work lands, and needs no person. Never
    /// beside a `.blocked` of the same message, which wins.
    case waiting(String)
    /// The `fd-blocked` form in the same message as a `BLOCKED:` line; always right after its
    /// `.blocked`, which clears any earlier form.
    case blockerForm(BlockerForm)
    /// The block is an outside input, not a question: always after its message's `.blocked` lines,
    /// and only when the last of them (the one stored) is the need. The controller files it as a
    /// need and frees the slot.
    case need(NeedSignal)
    /// The agent wrote words with no `BLOCKED:` line: whatever it said blocked it, it has gone
    /// on past it. The same rule the relaunch seed applies (`lastBlock`).
    case spoke
}

/// Scans one transcript/rollout record for what the agent says of itself. A cheap
/// substring check on the raw line gates the parse, so ordinary records cost one `contains`.
public enum AgentOutputScan {
    private static let blockedMarker = "BLOCKED:", waitingMarker = "WAITING:"

    /// Whether an agent's `BLOCKED:` lines are found: its records have a form this knows.
    public static func reads(_ agent: AgentID) -> Bool {
        switch agent {
        case .claude, .codex, .grok, .opencode: true
        // Nothing follows agy's transcript for what it says, and there is no real one here to test that by.
        case .gemini: false
        }
    }

    public static func signals(line: String, record: [String: Any]) -> [AgentOutputSignal] {
        var out: [AgentOutputSignal] = []
        if !line.contains(blockedMarker), !line.contains(waitingMarker) {
            // Gated on the role's spelling in the raw line, so a tool record costs one `contains`.
            if line.contains("assistant") || line.contains("agent_message"),
               assistantTexts(in: record).contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                out.append(.spoke)
            }
        } else {
            for text in assistantTexts(in: record) {
                let lines = blockedLines(in: text)
                for blocked in lines where !out.contains(.blocked(blocked)) { out.append(.blocked(blocked)) }
                if !lines.isEmpty, let form = BlockerForm.parse(in: text), !out.contains(.blockerForm(form)) { out.append(.blockerForm(form)) }
                if let need = need(lines: lines, text: text), !out.contains(.need(need)) { out.append(.need(need)) }
            }
            if out.isEmpty {
                let texts = assistantTexts(in: record)
                if let waiting = texts.flatMap(waitingLines).last {
                    out.append(.waiting(waiting))
                } else if !line.contains(blockedMarker), texts.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    out.append(.spoke)
                }
            }
        }
        return out
    }

    /// The need the message's LAST `BLOCKED:` line declares, since that is the block that is
    /// stored. The JSON wins over the line, since it can carry a probe; it also names the need for
    /// a plain line, unless that plain line follows a need line (a question after a need is a
    /// question, and the question path wins).
    private static func need(lines: [String], text: String) -> NeedSignal? {
        guard let last = lines.last else { return nil }
        let json = BlockerForm.parseNeed(in: text)
        if let line = NeedSignal.parse(blocked: last) { return json ?? line }
        return lines.contains { NeedSignal.parse(blocked: $0) != nil } ? nil : json
    }

    public static func blockedLines(in text: String) -> [String] { lines(in: text, after: blockedMarker) }
    public static func waitingLines(in text: String) -> [String] { lines(in: text, after: waitingMarker) }

    private static func lines(in text: String, after marker: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(marker) else { return nil }
            let rest = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : rest
        }
    }

    /// The block the agent's LAST words declare, from a transcript's tail (oldest line first): the
    /// last assistant text decides, so a block the agent has since spoken past is not one. Nil
    /// when that text has no `BLOCKED:` or `WAITING:` line; `isForWork` says which it was. What a relaunch seeds from, since the watchers
    /// start at a transcript's end.
    public static func lastBlock(inLines lines: [String]) -> (text: String, form: BlockerForm?, isForWork: Bool)? {
        for line in lines.reversed() {
            guard let data = line.data(using: .utf8),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            // A person spoke after the agent's last words: it has been answered.
            if isHumanPrompt(record) { return nil }
            let texts = assistantTexts(in: record).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard let text = texts.last else { continue }
            if let blocked = blockedLines(in: text).last { return (blocked, BlockerForm.parse(in: text), false) }
            return waitingLines(in: text).last.map { ($0, nil, true) }
        }
        return nil
    }

    /// A prompt a person (or Flight Deck for them) typed: a claude `user` record with text, not a
    /// tool result; a codex user `message` item or `user_message` event; an OpenCode user message; a
    /// grok `user_message_chunk`, which is a whole prompt.
    static func isHumanPrompt(_ record: [String: Any]) -> Bool {
        if record["type"] as? String == "user", let message = record["message"] as? [String: Any] {
            if let text = message["content"] as? String { return !text.isEmpty }
            if let parts = message["content"] as? [[String: Any]] { return parts.contains { $0["type"] as? String == "text" } }
            return false
        }
        if record["type"] as? String == "message", record["role"] as? String == "user" { return true }
        if grokUpdate(record)?.kind == "user_message_chunk" { return true }
        if let payload = record["payload"] as? [String: Any] {
            if payload["type"] as? String == "message", payload["role"] as? String == "user" {
                // Codex's own environment and instruction preambles are role user too; they come first.
                let texts = (payload["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                return !texts.contains { $0.hasPrefix("<environment_context>") || $0.hasPrefix("<user_instructions>") || $0.hasPrefix("# AGENTS.md") }
            }
            if payload["type"] as? String == "user_message" { return true }
        }
        return false
    }

    /// Text the agent itself wrote: claude `assistant` records; codex assistant `message` items
    /// and `agent_message` events; an OpenCode mirror's assistant `message` (`parts` of type
    /// `text`); a grok tab's `agent_message_chunk`, which is a whole message. Never a user record — the
    /// task prompt contains both words.
    static func assistantTexts(in record: [String: Any]) -> [String] {
        if record["type"] as? String == "message", record["role"] as? String == "assistant",
           let parts = record["parts"] as? [[String: Any]] {
            return parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        }
        if record["type"] as? String == "assistant",
           let message = record["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] {
            return content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        }
        if let payload = record["payload"] as? [String: Any] {
            if payload["type"] as? String == "message", payload["role"] as? String == "assistant",
               let content = payload["content"] as? [[String: Any]] {
                return content.compactMap { $0["text"] as? String }
            }
            if payload["type"] as? String == "agent_message", let message = payload["message"] as? String { return [message] }
        }
        if let update = grokUpdate(record), update.kind == "agent_message_chunk" { return [update.text] }
        return []
    }

    /// One line of a grok session's `updates.jsonl`: an ACP `session/update`.
    private static func grokUpdate(_ record: [String: Any]) -> (kind: String, text: String)? {
        guard let update = (record["params"] as? [String: Any])?["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String,
              let text = (update["content"] as? [String: Any])?["text"] as? String else { return nil }
        return (kind, text)
    }
}
