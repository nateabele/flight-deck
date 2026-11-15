import FleetKit
import Foundation
import IntakeKit

/// What a claude session is blocked on, derived on the Mac from a window of its transcript.
///
/// **Deliberately the phone's derivation and not a second one.** The lines are mapped with
/// `ClaudeTimelineMapper` — the same mapper whose output the phone receives as a page — and
/// then handed to `OpenPrompt.find`, the same function the phone runs over its feed. Nothing
/// here re-implements the call/result pairing or the question parse. Two implementations of
/// one rule is how the Mac ends up typing an answer at a dialog the phone was not looking at,
/// which is the specific failure this whole feature has to not have.
///
/// **The window is a tail, but a small one only nearly always proves there is none.** Claude
/// cannot proceed past a dialog, so the open call is always among the last *conversational*
/// records — but Claude Code also interleaves its own non-conversational bookkeeping lines
/// into the same transcript file, and those map to no items here, so a run of them can crowd
/// the real dialog out of a small window. A few rather than one, so that a `tool_result` for an
/// *earlier* call is in the window and cannot make an already-answered call look open — the
/// only way this can be wrong in the dangerous direction — but a miss at a small size is not by
/// itself proof of absence. `PromptService.openPrompt(inSession:)`, the caller, is what widens
/// when a read finds nothing here but reports more history above; this function itself stays a
/// pure, single-window derivation and does not know about retrying.
enum ClaudeOpenCall {
    /// `sidechain` is true for a subagent's own file; see `ClaudeTimelineMapper.items`.
    /// `named`: see `OpenPrompt.find`.
    static func find(
        in lines: [SourceLine], activity: SessionActivity?, sidechain: Bool = false,
        named: String? = nil
    ) -> OpenPrompt? {
        let items = lines.flatMap {
            ClaudeTimelineMapper.items(inLine: $0.text, at: $0.offset, sidechain: sidechain)
        }
        return OpenPrompt.find(
            in: items, agent: AgentID.claude.rawValue, activity: activity?.rawValue, named: named
        )
    }
}

/// Claude's conformance to `AgentOpenPromptReader`. Two lines, and deliberately a separate
/// type from `ClaudeOpenCall` itself: that enum is the pure derivation and is reached from
/// tests directly, while this is the capability the adapter hands out.
struct ClaudeOpenPromptReader: AgentOpenPromptReader {
    func openPrompt(
        inTranscriptTail lines: [SourceLine], activity: SessionActivity?
    ) -> OpenPrompt? {
        ClaudeOpenCall.find(in: lines, activity: activity)
    }

    func openPrompt(inSubagentTail lines: [SourceLine]) -> OpenPrompt? {
        ClaudeOpenCall.find(in: lines, activity: .waiting, sidechain: true)
    }

    func openPrompt(inSubagentTail lines: [SourceLine], named: String) -> OpenPrompt? {
        ClaudeOpenCall.find(in: lines, activity: .waiting, sidechain: true, named: named)
    }

    func openPrompt(inTranscriptTail lines: [SourceLine], named: String) -> OpenPrompt? {
        ClaudeOpenCall.find(in: lines, activity: .waiting, named: named)
    }

    /// `~/.claude/projects/<dir>/<conversation>/subagents/`, holding one `agent-<id>.jsonl` per
    /// background Agent (verified on claude 2.1.289).
    func subagentTranscripts(for transcript: URL) -> URL? {
        transcript.deletingPathExtension().appendingPathComponent("subagents", isDirectory: true)
    }
    /// The blocked `tool_use` is written when the dialog is raised (`ClaudeOpenCall`).
    var transcriptCarriesOpenPrompt: Bool { true }
}
