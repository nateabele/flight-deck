import Foundation

struct PendingDialog: Equatable, Sendable, Codable {
    let agentID: String?
    let callID: String
}

/// Which agent and call the dialog on screen belongs to, from the hook log.
///
/// claude draws a background subagent's permission dialog in the parent's TUI, so the
/// screen and the registry cannot say whose it is. `PermissionRequest` fires at raise; if it
/// does not carry `tool_use_id` itself, the `PreToolUse` that preceded it for the same tool
/// and input does (verified: `PreToolUse` carries `agent_id` and `tool_use_id`). Esc fires
/// no hook, so this never decides a dialog is still open: `PromptService` confirms against
/// the transcript.
struct DialogAttribution {
    enum Change: Equatable {
        case raised(UUID, PendingDialog)
        case cleared(UUID)
        case promptSubmitted(UUID, Date)
    }
    private struct Pre { let agentID: String?; let toolUseID: String; let tool: String?; let input: String? }
    private var recent: [UUID: [Pre]] = [:]
    private var pending: [UUID: PendingDialog] = [:]
    var now: () -> Date = Date.init

    /// Every conversation's attributed dialog, for `HookEventWatcher` to persist across a
    /// relaunch. See `restore(_:)`.
    var pendingDialogs: [UUID: PendingDialog] { pending }

    /// Seeds what an earlier run of the app left pending, before the backlog is replayed on
    /// top. A release swap relaunches the app while claude, and a subagent's dialog on its
    /// screen, keep running; without this the relaunched app no longer knew whose dialog it
    /// was. `PromptService` still confirms every attribution against the transcript.
    mutating func restore(_ dialogs: [UUID: PendingDialog]) {
        pending.merge(dialogs) { current, _ in current }
    }

    /// Drops one conversation's attributed dialog, which `SessionStore` saw end.
    mutating func forget(_ sessionID: UUID) {
        pending[sessionID] = nil
    }

    mutating func apply(_ r: HookEventRecord) -> Change? {
        switch r.event {
        case "PreToolUse":
            guard let id = r.toolUseID else { return nil }
            var list = recent[r.sessionID] ?? []
            list.append(Pre(agentID: r.agentID, toolUseID: id, tool: r.toolName, input: r.toolInput))
            recent[r.sessionID] = Array(list.suffix(32))
            return nil
        case "PermissionRequest":
            // A subagent's request always carries agent_id, so an id-less one is the main
            // agent's: matching nil == nil keeps a main-agent dialog from being attributed to
            // a subagent's identical recent call.
            let callID = r.toolUseID ?? recent[r.sessionID]?.last(where: {
                $0.tool == r.toolName && $0.input == r.toolInput && $0.agentID == r.agentID
            })?.toolUseID
            guard let callID else { return nil }
            // A request carrying its own tool_use_id but no agent_id: that id is unique, so
            // the PreToolUse with the same id names the agent.
            let agent = r.agentID
                ?? (r.toolUseID != nil ? recent[r.sessionID]?.last { $0.toolUseID == callID }?.agentID : nil)
            let dialog = PendingDialog(agentID: agent, callID: callID)
            pending[r.sessionID] = dialog
            return .raised(r.sessionID, dialog)
        case "PostToolUse":
            guard let id = r.toolUseID, pending[r.sessionID]?.callID == id else { return nil }
            pending[r.sessionID] = nil
            return .cleared(r.sessionID)
        case "UserPromptSubmit":
            // Only the main agent's dialog: Esc is the one way to submit a prompt past it,
            // and Esc fires no hook. A subagent's dialog stays up through the parent's next
            // turn — a background task finishing is delivered as one — and dropping it here
            // left "The Plan" (2026-10-09) with no card for a dialog still on screen.
            if pending[r.sessionID]?.agentID == nil { pending[r.sessionID] = nil }
            return .promptSubmitted(r.sessionID, now())
        case "SessionEnd":
            pending[r.sessionID] = nil
            recent[r.sessionID] = nil
            return .cleared(r.sessionID)
        default:
            return nil
        }
    }
}
