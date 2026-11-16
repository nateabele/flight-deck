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
///
/// **A queue per conversation, and the dialog on screen is its FRONT.** When an agent makes
/// several calls in one turn that each need permission, claude sends one `PermissionRequest`
/// per call, all at once, but draws the dialogs one at a time, oldest first. "Prep"
/// (2026-11-15): a web-fetch subagent ran five WebFetches in parallel, and five requests
/// landed within two seconds. This type kept only the newest, so the phone offered Allow for
/// the fifth URL. The tap pressed Return on the dialog actually drawn, the first URL's. The
/// card then stayed on the fifth URL, which nothing resolved, while the screen showed the
/// second.
///
/// So a request joins the back of its conversation's queue, and a `PostToolUse` removes its
/// call wherever it is. Only a change of front is reported.
struct DialogAttribution {
    enum Change: Equatable {
        /// The dialog on screen for this conversation is now this one.
        case raised(UUID, PendingDialog)
        /// No dialog is attributed for this conversation any more.
        case cleared(UUID)
        case promptSubmitted(UUID, Date)
    }
    private struct Pre { let agentID: String?; let toolUseID: String; let tool: String?; let input: String? }
    private var recent: [UUID: [Pre]] = [:]
    private var queues: [UUID: [PendingDialog]] = [:]
    var now: () -> Date = Date.init

    /// Every conversation's queue, for `HookEventWatcher` to persist across a relaunch. See
    /// `restore(_:)`.
    var pendingQueues: [UUID: [PendingDialog]] { queues }

    /// Every conversation's dialog on screen: the front of its queue.
    var pendingDialogs: [UUID: PendingDialog] { queues.compactMapValues(\.first) }

    /// Seeds what an earlier run of the app left pending, before the backlog is replayed on
    /// top. A release swap relaunches the app while claude, and a subagent's dialog on its
    /// screen, keep running; without this the relaunched app no longer knew whose dialog it
    /// was. `PromptService` still confirms every attribution against the transcript.
    mutating func restore(_ saved: [UUID: [PendingDialog]]) {
        queues.merge(saved.filter { !$0.value.isEmpty }) { current, _ in current }
    }

    /// Drops one conversation's whole queue, which `SessionStore` saw end.
    mutating func forget(_ sessionID: UUID) {
        queues[sessionID] = nil
    }

    /// Drops the front of one conversation's queue (the dialog whose wait `SessionStore` saw
    /// end) and returns the new front, the next dialog claude draws.
    mutating func retireFront(_ sessionID: UUID) -> PendingDialog? {
        guard var queue = queues[sessionID], !queue.isEmpty else { return nil }
        queue.removeFirst()
        queues[sessionID] = queue.isEmpty ? nil : queue
        return queue.first
    }

    /// Drops one call from a conversation's queue, wherever it is. The Mac typed its answer,
    /// so its dialog is gone before claude writes a hook line for it. Returns the new front.
    mutating func resolve(_ sessionID: UUID, callID: String) -> PendingDialog? {
        remove(sessionID) { $0.callID == callID }
        return queues[sessionID]?.first
    }

    mutating func apply(_ r: HookEventRecord) -> [Change] {
        switch r.event {
        case "PreToolUse":
            guard let id = r.toolUseID else { return [] }
            var list = recent[r.sessionID] ?? []
            list.append(Pre(agentID: r.agentID, toolUseID: id, tool: r.toolName, input: r.toolInput))
            recent[r.sessionID] = Array(list.suffix(32))
            return []
        case "PermissionRequest":
            // A subagent's request always carries agent_id, so an id-less one is the main
            // agent's: matching nil == nil keeps a main-agent dialog from being attributed to
            // a subagent's identical recent call. A call already queued is skipped, so two
            // identical parallel calls are attributed to two calls, not one twice.
            let queued = Set((queues[r.sessionID] ?? []).map(\.callID))
            let callID = r.toolUseID ?? recent[r.sessionID]?.last(where: {
                $0.tool == r.toolName && $0.input == r.toolInput && $0.agentID == r.agentID
                    && !queued.contains($0.toolUseID)
            })?.toolUseID
            guard let callID, !queued.contains(callID) else { return [] }
            // A request carrying its own tool_use_id but no agent_id: that id is unique, so
            // the PreToolUse with the same id names the agent.
            let agent = r.agentID
                ?? (r.toolUseID != nil ? recent[r.sessionID]?.last { $0.toolUseID == callID }?.agentID : nil)
            let before = queues[r.sessionID]?.first
            queues[r.sessionID, default: []].append(PendingDialog(agentID: agent, callID: callID))
            return front(r.sessionID, movedFrom: before)
        case "PostToolUse":
            guard let id = r.toolUseID else { return [] }
            let before = queues[r.sessionID]?.first
            remove(r.sessionID) { $0.callID == id }
            return front(r.sessionID, movedFrom: before)
        case "UserPromptSubmit":
            // Only the main agent's dialogs: Esc is the one way to submit a prompt past one,
            // and Esc fires no hook. A subagent's dialog stays up through the parent's next
            // turn — a background task finishing is delivered as one — and dropping it here
            // left "The Plan" (2026-10-09) with no card for a dialog still on screen.
            let before = queues[r.sessionID]?.first
            remove(r.sessionID) { $0.agentID == nil }
            return front(r.sessionID, movedFrom: before) + [.promptSubmitted(r.sessionID, now())]
        case "SessionEnd":
            queues[r.sessionID] = nil
            recent[r.sessionID] = nil
            return [.cleared(r.sessionID)]
        default:
            return []
        }
    }

    private mutating func remove(_ sessionID: UUID, where match: (PendingDialog) -> Bool) {
        guard var queue = queues[sessionID] else { return }
        queue.removeAll(where: match)
        queues[sessionID] = queue.isEmpty ? nil : queue
    }

    /// The change to report when the front may have moved: nothing if it did not.
    private func front(_ sessionID: UUID, movedFrom before: PendingDialog?) -> [Change] {
        let after = queues[sessionID]?.first
        guard after != before else { return [] }
        return [after.map { .raised(sessionID, $0) } ?? .cleared(sessionID)]
    }
}
