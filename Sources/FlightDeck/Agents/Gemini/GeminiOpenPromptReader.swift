import FleetKit
import Foundation

/// What an agy tab is blocked on, read from the conversation's step store.
///
/// **The transcript cannot answer this, which is why this reader needs the transcript's PATH
/// rather than its lines.** agy writes a step to `transcript_full.jsonl` only once it is DONE,
/// ERROR or similar; a step WAITING on the user's approval is in `conversations/<id>.db` alone,
/// as a row with status 9 whose payload names the call (agy-tui-facts §4). So the window of
/// lines `PromptService` reads is ignored, and `openPrompt(inTranscriptAt:…)` goes from the
/// transcript's path to the conversation's step store, read-only.
///
/// Every agy approval is a permission (allow/deny); agy has no `AskUserQuestion` equivalent in
/// any capture, so this never produces `.question`.
struct GeminiOpenPromptReader: AgentOpenPromptReader {
    /// The store read, injectable so a test needs no SQLite file.
    var pendingCall: @Sendable (URL) -> GeminiPendingCall? = { GeminiStepStore.pendingCall(in: $0) }

    func openPrompt(inTranscriptAt url: URL, tail lines: [SourceLine], activity: SessionActivity?) -> OpenPrompt? {
        guard activity == .waiting, let conversation = GeminiPaths.conversation(ofTranscript: url),
              let call = pendingCall(conversation.paths.stepStore(conversation.id))
        else { return nil }
        return Self.prompt(for: call)
    }

    static func prompt(for call: GeminiPendingCall) -> OpenPrompt {
        let args = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any] ?? [:]
        let summary = (args["toolSummary"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? ToolInputSummary.text(for: args)
        return .permission(callID: call.callID, tool: call.tool, summary: summary)
    }

    /// From the stored arguments and never `open`'s summary, which prefers `toolSummary`: the model's
    /// own description of the call, and the model is who the policy is judging.
    func pendingCalls(for open: OpenPrompt, inTranscriptAt url: URL, tail lines: [SourceLine]) -> [PendingToolCall]? {
        guard let conversation = GeminiPaths.conversation(ofTranscript: url),
              let calls = GeminiStepStore.pendingCalls(in: conversation.paths.stepStore(conversation.id)),
              calls.contains(where: { $0.callID == open.callID }),
              // `ask_question`, `ask_permission`: something put to the person in agy's own words. No
              // capture shows that dialog, and an allow would pick its first row.
              !calls.contains(where: { $0.tool.hasPrefix("ask_") })
        else { return [] }
        let inputs = calls.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.argumentsJSON.utf8))) as? [String: Any] }
        // One that is not an object was not read, and it may be the one on screen.
        guard inputs.count == calls.count else { return [] }
        return zip(calls, inputs).map { PendingToolCall(agent: .gemini, tool: $0.tool, input: $1) }
    }

    /// No path, no store: nothing can be derived from lines alone (see the type's comment).
    func openPrompt(inTranscriptTail lines: [SourceLine], activity: SessionActivity?) -> OpenPrompt? { nil }

    /// agy's subagents run as separate conversations (`parent_conversation_id` in the summaries
    /// index), each with its own step store; none of their dialogs is drawn in a parent tab in
    /// any capture, so there is no subagent file to look in.
    func subagentTranscripts(for transcript: URL) -> URL? { nil }
    func openPrompt(inSubagentTail lines: [SourceLine]) -> OpenPrompt? { nil }

    /// agy writes no WAITING step to `transcript_full.jsonl` (see the type's comment), so the
    /// phone's copy of the transcript holds nothing to derive the dialog from: the Mac sends it.
    var transcriptCarriesOpenPrompt: Bool { false }
}
