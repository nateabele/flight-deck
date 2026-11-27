import Foundation

// A tab's live model, effort and mode, read from what each agent already writes or draws. Pure:
// every function takes bytes or screen text the caller read, so each source is tested from a
// captured sample. The phone's session sheet shows the result read only.
//
// Each source was probed against the live TUI on 2026-11-26 (claude 2.1.332, codex 0.172.0,
// grok 1.0.77): a change made in the TUI, with no turn after it, and how fast each source
// followed it.
//
// - **claude**: model and effort from Flight Deck's status line (`statusline.sh` writes
//   `<tab>.settings.json`; claude re-runs the status line ~0.3 s after `/model`, `/effort` and
//   a plan-mode toggle). The permission mode is on NO file until the next prompt: the status
//   line's stdin has no mode field, no hook fires on Shift+Tab, and the transcript records it
//   only on the next user record. So the mode is read off the footer (`⏸ plan mode on`), and
//   the transcript is the fallback for a tab whose screen cannot be read.
// - **codex**: the rollout's `event_msg` `thread_settings_applied`, written within 1 ms of every
//   change (`/model`, `/permissions`, Shift+Tab into plan) with no turn, and `turn_context` per
//   turn. The newest of either wins.
// - **grok**: `summary.json`'s `current_model_id` and `reasoning_effort`, rewritten ~0.2 s after
//   a change. The mode is on the composer's bottom border (`Grok 4.7 (high) · plan ─╯`); the
//   files hold only part of it (`plan_mode.json`, `events.jsonl`'s `yolo_toggled`), and
//   auto-review is on none of them, so the files are the fallback.

/// One setting, in the shape the wire carries (`WireAgentSettingRow`; IntakeKit does not link
/// FleetKit).
public struct AgentSettingRow: Equatable, Sendable {
    public var key: String
    public var title: String
    public var value: String
    public var label: String
    public init(key: String, title: String, value: String, label: String = "") {
        self.key = key; self.title = title; self.value = value; self.label = label
    }

    static func model(_ id: String, name: String? = nil) -> AgentSettingRow {
        AgentSettingRow(key: "model", title: "Model", value: id, label: name ?? "")
    }

    static func effort(_ level: String) -> AgentSettingRow {
        AgentSettingRow(key: "effort", title: "Effort", value: level, label: AgentSettingWords.effort(level))
    }

    static func mode(_ value: String, label: String) -> AgentSettingRow {
        AgentSettingRow(key: "mode", title: "Mode", value: value, label: label)
    }
}

public struct AgentSettingsReading: Equatable, Sendable {
    public var rows: [AgentSettingRow]
    public var readAt: Date?
    public init(rows: [AgentSettingRow], readAt: Date?) { self.rows = rows; self.readAt = readAt }

    /// nil for no rows, so a tab that has recorded nothing sends nothing.
    static func nonEmpty(_ rows: [AgentSettingRow], readAt: Date?) -> AgentSettingsReading? {
        rows.isEmpty ? nil : AgentSettingsReading(rows: rows, readAt: readAt)
    }
}

enum AgentSettingWords {
    static func effort(_ level: String) -> String {
        switch level {
        case "minimal": "Minimal"
        case "low": "Low"
        case "medium": "Medium"
        case "high": "High"
        case "xhigh": "Extra high"
        case "max": "Max"
        case "none": "None"
        default: level
        }
    }

    static func date(_ raw: Any?) -> Date? { ClaudeUsageFile.date(raw) }

    static func object(_ line: Substring) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    /// The text's lines, newest first, skipping a first line a tail read may have cut in two.
    static func linesNewestFirst(_ text: String) -> [Substring] {
        text.split(separator: "\n", omittingEmptySubsequences: true).reversed()
    }
}

// MARK: - claude

public enum ClaudeSettingsParser {
    /// The file `statusline.sh`'s `record_settings` writes, one per tab:
    /// `{"v":1,"readAt":…,"fp":…,"model":"claude-opus-5-5","modelName":"Opus 5.5","effort":"high","fastMode":false}`.
    public struct StatusFile: Equatable, Sendable {
        public var readAt: Date
        public var model: String?
        public var modelName: String?
        public var effort: String?
        public var fastMode: Bool?
    }

    /// `<tab or claude session id>.settings.json` in the usage directory.
    public static func statusFileName(_ stem: String) -> String { "\(stem).settings.json" }

    public static func statusFile(_ data: Data) -> StatusFile? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let v = (obj["v"] as? NSNumber)?.intValue, v <= 1,
              let readAt = AgentSettingWords.date(obj["readAt"]) else { return nil }
        return StatusFile(readAt: readAt, model: obj["model"] as? String, modelName: obj["modelName"] as? String,
                          effort: obj["effort"] as? String, fastMode: obj["fastMode"] as? Bool)
    }

    /// The permission mode the footer names, as claude spells it in its hooks and transcript.
    /// The footer says "manual" where the transcript says `default`.
    static let footerModes: [(phrase: String, mode: String)] = [
        ("auto mode on", "auto"),
        ("manual mode on", "default"),
        ("accept edits on", "acceptEdits"),
        ("plan mode on", "plan"),
        ("bypass permissions on", "bypassPermissions"),
        ("don't ask on", "dontAsk"),
    ]

    /// The mode on claude's footer (`⏵⏵ accept edits on (shift+tab to cycle)`, `⏸ plan mode on`),
    /// or nil when no footer line is on screen (a dialog, a shell, a screen not yet drawn). Only a
    /// line that STARTS with the mode glyph counts, read from the bottom, so a conversation row
    /// quoting the words is never taken for the footer.
    public static func screenMode(_ viewport: String) -> String? {
        for line in viewport.components(separatedBy: "\n").reversed() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("⏵⏵ ") || text.hasPrefix("⏸ ") else { continue }
            for (phrase, mode) in footerModes where text.contains(" \(phrase)") { return mode }
        }
        return nil
    }

    /// The newest model, effort and permission mode in a transcript's tail: `assistant` records
    /// carry `message.model` and a top-level `effort`; `user` and `permission-mode` records carry
    /// `permissionMode`. These move only with a turn, so this is the fallback, not the source.
    public static func transcript(_ tail: String) -> (model: String?, effort: String?, mode: String?, at: Date?) {
        var model: String?, effort: String?, mode: String?, at: Date?
        for line in AgentSettingWords.linesNewestFirst(tail) {
            if model != nil, effort != nil, mode != nil { break }
            let isAssistant = line.contains("\"type\":\"assistant\"")
            guard isAssistant || line.contains("\"permissionMode\""),
                  let obj = AgentSettingWords.object(line) else { continue }
            if at == nil { at = AgentSettingWords.date(obj["timestamp"]) }
            if isAssistant, obj["isSidechain"] as? Bool != true {
                if model == nil, let m = (obj["message"] as? [String: Any])?["model"] as? String, m != "<synthetic>" { model = m }
                if effort == nil, let e = obj["effort"] as? String { effort = e }
            }
            if mode == nil, obj["isSidechain"] as? Bool != true, let m = obj["permissionMode"] as? String { mode = m }
        }
        return (model, effort, mode, at)
    }

    public static func modeLabel(_ mode: String) -> String {
        switch mode {
        case "default": "Manual"
        case "acceptEdits": "Accept edits"
        case "plan": "Plan"
        case "auto": "Auto"
        case "bypassPermissions": "Bypass permissions"
        case "dontAsk": "Don't ask"
        default: mode
        }
    }

    /// The rows: the status-line file first, the screen for the mode, the transcript for
    /// whatever neither had.
    public static func reading(statusFile: StatusFile?, screenMode: String?, transcriptTail: String?) -> AgentSettingsReading? {
        let fallback = transcriptTail.map(transcript)
        var rows: [AgentSettingRow] = []
        if let id = statusFile?.model ?? fallback?.model {
            rows.append(.model(id, name: statusFile?.model != nil ? statusFile?.modelName : nil))
        }
        if let effort = statusFile?.effort ?? fallback?.effort { rows.append(.effort(effort)) }
        if let mode = screenMode ?? fallback?.mode { rows.append(.mode(mode, label: modeLabel(mode))) }
        if statusFile?.fastMode == true {
            rows.append(AgentSettingRow(key: "fast", title: "Fast mode", value: "true", label: "On"))
        }
        let readAt = [statusFile?.readAt, fallback?.at].compactMap { $0 }.max()
        return AgentSettingsReading.nonEmpty(rows, readAt: screenMode != nil ? nil : readAt)
    }
}

// MARK: - codex

public enum CodexSettingsParser {
    /// The newest settings in a rollout's tail: an `event_msg` `thread_settings_applied`
    /// (written on every change, no turn needed) or a `turn_context` (every turn), whichever is
    /// later in the file.
    public static func reading(rolloutTail: String) -> AgentSettingsReading? {
        for line in AgentSettingWords.linesNewestFirst(rolloutTail) {
            let applied = line.contains("\"thread_settings_applied\"")
            guard applied || line.contains("\"turn_context\""),
                  let obj = AgentSettingWords.object(line),
                  let payload = obj["payload"] as? [String: Any] else { continue }
            let settings: [String: Any]
            if applied {
                guard obj["type"] as? String == "event_msg", payload["type"] as? String == "thread_settings_applied",
                      let s = payload["thread_settings"] as? [String: Any] else { continue }
                settings = s
            } else {
                guard obj["type"] as? String == "turn_context" else { continue }
                settings = payload
            }
            return reading(settings, at: AgentSettingWords.date(obj["timestamp"]))
        }
        return nil
    }

    static func reading(_ s: [String: Any], at: Date?) -> AgentSettingsReading? {
        var rows: [AgentSettingRow] = []
        let collaboration = s["collaboration_mode"] as? [String: Any]
        if let model = s["model"] as? String { rows.append(.model(model)) }
        // `thread_settings_applied` spells it `reasoning_effort`, `turn_context` `effort`.
        if let effort = (s["reasoning_effort"] ?? s["effort"]) as? String { rows.append(.effort(effort)) }
        if let mode = collaboration?["mode"] as? String {
            rows.append(.mode(mode, label: mode == "plan" ? "Plan" : mode == "default" ? "Default" : mode))
        }
        if let sandbox = sandbox(s) {
            rows.append(AgentSettingRow(key: "sandbox", title: "Sandbox", value: sandbox, label: sandboxLabel(sandbox)))
        }
        if let policy = s["approval_policy"] as? String {
            let reviewer = s["approvals_reviewer"] as? String
            rows.append(AgentSettingRow(key: "approvals", title: "Approvals", value: policy,
                                        label: approvalLabel(policy, reviewer: reviewer)))
        }
        return AgentSettingsReading.nonEmpty(rows, readAt: at)
    }

    /// `turn_context.sandbox_policy.type` (`workspace-write`), else the permission profile's id
    /// (`:workspace`), which is all `thread_settings_applied` carries.
    static func sandbox(_ s: [String: Any]) -> String? {
        if let type = (s["sandbox_policy"] as? [String: Any])?["type"] as? String { return type }
        switch (s["active_permission_profile"] as? [String: Any])?["id"] as? String {
        case ":workspace": return "workspace-write"
        case ":read-only": return "read-only"
        case ":danger-full-access": return "danger-full-access"
        case let id?: return id
        case nil: return nil
        }
    }

    static func sandboxLabel(_ sandbox: String) -> String {
        switch sandbox {
        case "workspace-write": "Workspace"
        case "read-only": "Read only"
        case "danger-full-access": "Full access"
        default: sandbox
        }
    }

    static func approvalLabel(_ policy: String, reviewer: String?) -> String {
        let words: String = switch policy {
        case "on-request": "Ask when needed"
        case "untrusted": "Ask for untrusted commands"
        case "on-failure": "Ask on failure"
        case "never": "Never ask"
        default: policy
        }
        return reviewer == "auto_review" ? "\(words) · auto review" : words
    }
}

// MARK: - grok

public enum GrokSettingsParser {
    /// `summary.json` beside the session's `updates.jsonl`.
    public static let summaryName = "summary.json"
    public static let planModeName = "plan_mode.json"
    public static let eventsName = "events.jsonl"

    public static func summary(_ data: Data) -> (model: String?, effort: String?, at: Date?)? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (obj["current_model_id"] as? String, obj["reasoning_effort"] as? String,
                AgentSettingWords.date(obj["updated_at"]))
    }

    /// The mode the composer's bottom border names: `─ Grok 4.7 (high) · plan ─╯`, nothing after
    /// the effort in Normal mode. nil when no such border is on screen.
    public static func screenMode(_ viewport: String) -> String? {
        for line in viewport.components(separatedBy: "\n").reversed() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasSuffix("─╯"), let close = text.range(of: ")", options: .backwards) else { continue }
            let tail = text[close.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " ─╯"))
            if tail.isEmpty { return "normal" }
            guard tail.hasPrefix("· ") else { continue }
            let mode = String(tail.dropFirst(2))
            return ["plan", "plan approval", "auto-review", "always-approve"].contains(mode) ? mode : nil
        }
        return nil
    }

    /// The part of the mode the session's files hold, for a tab whose screen cannot be read:
    /// plan when `plan_mode.json` is `Active` or `Pending`, always-approve when the newest
    /// `yolo_toggled` turned it on. nil otherwise: auto-review is written nowhere per session,
    /// so "no file says so" is not "normal".
    public static func fileMode(planMode: Data?, eventsTail: String?) -> String? {
        if let planMode, let obj = (try? JSONSerialization.jsonObject(with: planMode)) as? [String: Any] {
            if obj["awaiting_plan_approval"] as? Bool == true { return "plan approval" }
            if let state = obj["state"] as? String, state == "Active" || state == "Pending" { return "plan" }
        }
        for line in AgentSettingWords.linesNewestFirst(eventsTail ?? "") where line.contains("\"yolo_toggled\"") {
            guard let obj = AgentSettingWords.object(line) else { continue }
            return obj["enabled"] as? Bool == true ? "always-approve" : nil
        }
        return nil
    }

    public static func modeLabel(_ mode: String) -> String {
        switch mode {
        case "normal": "Normal"
        case "plan": "Plan"
        case "plan approval": "Plan, awaiting approval"
        case "auto-review": "Auto review"
        case "always-approve": "Always approve"
        default: mode
        }
    }

    public static func reading(summary: Data?, screenMode: String?, fileMode: String?) -> AgentSettingsReading? {
        let s = summary.flatMap(self.summary)
        var rows: [AgentSettingRow] = []
        if let model = s?.model { rows.append(.model(model)) }
        if let effort = s?.effort { rows.append(.effort(effort)) }
        if let mode = screenMode ?? fileMode { rows.append(.mode(mode, label: modeLabel(mode))) }
        return AgentSettingsReading.nonEmpty(rows, readAt: screenMode != nil ? nil : s?.at)
    }
}

// MARK: - gemini (agy)

// Probed on agy 1.5.18 (2026-11-26). Nothing on disk moves between a change and the end of the
// next turn: Shift+Tab writes nothing at all, and `/model` lands in the transcript with the next
// reply. The footer follows both at once (`auto · Gemini 3.8 Flash · low`, no mode label in the
// default mode), so the screen is the source and the transcript's newest `PLANNER_RESPONSE`
// model slug (`gemini-3.8-flash-low`, the effort as its suffix) is the fallback.
public enum GeminiSettingsParser {
    static let modes = ["accept-edits", "auto", "plan"]
    static let efforts = ["minimal", "low", "medium", "high", "xhigh", "max"]

    /// The footer's right-hand part: `[<mode> · ]<model name> · <effort>`, read from the bottom.
    /// The left part (`? for shortcuts`) is set off by a run of spaces.
    public static func screen(_ viewport: String) -> (mode: String, model: String, effort: String)? {
        for line in viewport.components(separatedBy: "\n").reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let right = trimmed.components(separatedBy: "   ").last?.trimmingCharacters(in: .whitespaces) ?? trimmed
            var parts = right.components(separatedBy: " · ")
            guard parts.count >= 2, let effort = parts.last, efforts.contains(effort) else { continue }
            parts.removeLast()
            var mode = "default"
            if parts.count >= 2, modes.contains(parts[0]) { mode = parts.removeFirst() }
            let model = parts.joined(separator: " · ")
            guard model.hasPrefix("Gemini") || model.contains(" ") else { continue }
            return (mode, model, effort)
        }
        return nil
    }

    /// The newest reply's model slug in `transcript_full.jsonl`'s tail, with its effort suffix.
    public static func transcript(_ tail: String) -> (model: String, effort: String?, at: Date?)? {
        for line in AgentSettingWords.linesNewestFirst(tail) where line.contains("\"PLANNER_RESPONSE\"") {
            guard let obj = AgentSettingWords.object(line), let model = obj["model"] as? String else { continue }
            let effort = efforts.first { model.hasSuffix("-\($0)") }
            return (model, effort, AgentSettingWords.date(obj["created_at"]))
        }
        return nil
    }

    public static func modeLabel(_ mode: String) -> String {
        switch mode {
        case "default": "Request review"
        case "accept-edits": "Accept edits"
        case "auto": "Auto"
        case "plan": "Plan"
        default: mode
        }
    }

    public static func reading(viewport: String?, transcriptTail: String?) -> AgentSettingsReading? {
        if let s = viewport.flatMap(screen) {
            return AgentSettingsReading(rows: [.model(s.model), .effort(s.effort), .mode(s.mode, label: modeLabel(s.mode))],
                                        readAt: nil)
        }
        guard let t = transcriptTail.flatMap(transcript) else { return nil }
        var rows: [AgentSettingRow] = [.model(t.model)]
        if let effort = t.effort { rows.append(.effort(effort)) }
        return AgentSettingsReading(rows: rows, readAt: t.at)
    }
}

// MARK: - opencode

// Probed on OpenCode 1.18.34 (2026-11-26). A change in the TUI (Tab to another agent, the model
// picker, ctrl+t for the variant, auto-approve) tells the server nothing until the next prompt,
// which carries them. So the composer's footer line (`Reviewer auto · DeepSeek V4.1 Flash Free
// OpenCode · low`) is the live source and `GET /session/:id` (`agent`, `model.{providerID,id,
// variant}`, as of the last prompt) the fallback. Auto-approve lives only in the TUI's memory.
public enum OpenCodeSettingsParser {
    /// The footer line: the composer row just above its `╹▀▀▀` bottom edge, in the left column.
    public static func screen(_ viewport: String) -> (agent: String, auto: Bool, model: String, variant: String?)? {
        let lines = viewport.components(separatedBy: "\n")
        guard let edge = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("╹▀") }),
              edge > 0 else { return nil }
        var text = lines[edge - 1].trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("┃") else { return nil }
        text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        if let gap = text.range(of: "   ") { text = String(text[..<gap.lowerBound]) }
        var parts = text.components(separatedBy: " · ")
        guard parts.count >= 2 else { return nil }
        var head = parts.removeFirst()
        let auto = head.hasSuffix(" auto")
        if auto { head = String(head.dropLast(5)) }
        guard !head.isEmpty, !head.contains(" ") else { return nil }
        let variant = parts.count >= 2 ? parts.removeLast() : nil
        return (head, auto, parts.joined(separator: " · "), variant)
    }

    /// `GET /session/:id`'s body: the agent and model of the last prompt.
    public static func session(_ data: Data) -> (agent: String?, model: String?, variant: String?, at: Date?)? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let model = obj["model"] as? [String: Any]
        let id = model.flatMap { m -> String? in
            guard let id = m["id"] as? String else { return nil }
            return (m["providerID"] as? String).map { "\($0)/\(id)" } ?? id
        }
        let variant = (model?["variant"] as? String).flatMap { $0 == "default" ? nil : $0 }
        let updated = ((obj["time"] as? [String: Any])?["updated"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return (obj["agent"] as? String, id, variant, updated)
    }

    static func agentRow(_ agent: String) -> AgentSettingRow {
        AgentSettingRow(key: "agent", title: "Agent", value: agent.lowercased(), label: agent.prefix(1).uppercased() + agent.dropFirst())
    }

    static func variantRow(_ variant: String) -> AgentSettingRow {
        AgentSettingRow(key: "effort", title: "Variant", value: variant, label: AgentSettingWords.effort(variant))
    }

    public static func reading(viewport: String?, session: Data?) -> AgentSettingsReading? {
        let server = session.flatMap(self.session)
        if let s = viewport.flatMap(screen) {
            // The screen names the model in words; the server's id is the same model only when the
            // TUI has not switched since the last prompt, so it is not shown beside it.
            var rows: [AgentSettingRow] = [agentRow(s.agent), .model(s.model)]
            if let variant = s.variant { rows.append(variantRow(variant)) }
            rows.append(AgentSettingRow(key: "autoApprove", title: "Auto-approve", value: s.auto ? "true" : "false",
                                        label: s.auto ? "On" : "Off"))
            return AgentSettingsReading(rows: rows, readAt: nil)
        }
        guard let server else { return nil }
        var rows: [AgentSettingRow] = []
        if let agent = server.agent { rows.append(agentRow(agent)) }
        if let model = server.model { rows.append(.model(model)) }
        if let variant = server.variant { rows.append(variantRow(variant)) }
        return AgentSettingsReading.nonEmpty(rows, readAt: server.at)
    }
}
