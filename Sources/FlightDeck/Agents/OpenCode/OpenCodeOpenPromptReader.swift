import FleetKit
import Foundation
import IntakeKit

/// What an OpenCode tab is blocked on, derived from the tail of its mirror.
///
/// The phone's derivation, run on the Mac, for `ClaudeOpenCall`'s reason: the lines go through
/// `OpenCodeTimelineMapper` — the mapper whose output the phone receives — and then into
/// `OpenPrompt.find`, the function the phone runs over that feed. One rule, one implementation.
///
/// It works because the mirror logs OpenCode's requests as `prompt.asked` / `prompt.resolved`
/// records keyed by the REQUEST id (`per_…`, `que_…`), and the mapper turns those into a call
/// and its result. So the call id the phone's card carries back is the id OpenCode's reply
/// endpoint takes, and `OpenCodePromptResponder` needs no lookup to answer it.
struct OpenCodeOpenPromptReader: AgentOpenPromptReader {
    /// **true.** OpenCode itself persists no pending request, but Flight Deck's mirror does:
    /// the runtime APPENDS a `prompt.asked` record the moment `permission.asked` /
    /// `question.asked` arrives (and on reconnect, for one raised while nobody listened), so a
    /// new dialog moves the mirror's stamp and the phone — whose feed IS the mirror, through
    /// `OpenCodeTimelineMapper` — derives the card itself with `OpenPrompt.find`.
    var transcriptCarriesOpenPrompt: Bool { true }

    func openPrompt(inTranscriptTail lines: [SourceLine], activity: SessionActivity?) -> OpenPrompt? {
        let items = lines.flatMap { OpenCodeTimelineMapper.items(inLine: $0.text, at: $0.offset) }
        return OpenPrompt.find(
            in: items, agent: AgentID.opencode.rawValue, activity: activity?.rawValue
        )
    }

    /// The one request, because the answer names it by id: no other can be approved by mistake.
    ///
    /// Read from the record rather than the timeline row, which falls back to the patterns. For a
    /// shell those are the commands split apart, with `cd` left out and how they were joined lost,
    /// and for `external_directory` only a folder, so they only ever count against the request.
    ///
    /// `doom_loop` is in no table and cannot be approved: OpenCode asks it when the agent has made one
    /// call three times running, and whether to let it go on is the question, not whether it is safe.
    ///
    /// **A request leaves out two things that decide the answer.** A shell's `workdir`, which OpenCode
    /// tells the model to use in place of `cd`: `rm -rf hooks` is one thing in the project and another in
    /// its `.git`. And, for a file outside the project, whether the tool reads it or writes it. Both are
    /// in the call's own record (`prompt.call`), and without that one neither request can be approved.
    func pendingCalls(for open: OpenPrompt, inTranscriptAt url: URL, tail lines: [SourceLine]) -> [PendingToolCall]? {
        func records(naming id: String) -> some Sequence<[String: Any]> {
            lines.reversed().lazy.filter { $0.text.contains(id) }.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.text.utf8))) as? [String: Any] }
        }
        for record in records(naming: open.callID) where record["type"] as? String == "prompt.asked" && record["id"] as? String == open.callID {
            let permission = record["permission"] as? String ?? "", metadata = record["metadata"] as? [String: Any] ?? [:]
            let source = (record["call"] as? String).flatMap { id in
                records(naming: id).first { $0["type"] as? String == "prompt.call" && $0["call"] as? String == id }
            }
            let call = PendingToolCall(
                agent: .opencode, tool: permission, input: metadata, isBuiltIn: source != nil || !["bash", "external_directory"].contains(permission),
                directory: source?["workdir"] as? String, onlyReads: ["read", "glob", "grep", "list"].contains(source?["tool"] as? String ?? ""))
            if call.isKnown { return [call] }
            return [PendingToolCall(agent: .opencode, tool: permission, input: ["metadata": metadata, "patterns": record["patterns"] ?? []],
                                    isBuiltIn: false)]
        }
        return nil
    }

    /// **nil, because there is no second file to look in.** An OpenCode subagent is a child
    /// SESSION whose requests the runtime routes onto its root's tab and writes into the ROOT's
    /// mirror (`OpenCodeRuntime.apply(_:toChildOf:)`), so a child's dialog is already in the
    /// lines `openPrompt(inTranscriptTail:)` reads — the gap this hook exists for is closed by
    /// construction.
    func subagentTranscripts(for transcript: URL) -> URL? { nil }

    func openPrompt(inSubagentTail lines: [SourceLine]) -> OpenPrompt? { nil }
}
