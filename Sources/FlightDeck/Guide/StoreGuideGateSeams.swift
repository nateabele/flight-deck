import FleetKit
import Foundation
import GuideKit
import IntakeKit

/// `GuideGate`'s view of the app: the store, and the two services that read a tab's transcript.
///
/// Weak throughout. The store owns the gate, the gate owns this, and both services hold the store.
@MainActor
final class StoreGuideGateSeams: GuideGateSeams {
    private weak var store: SessionStore?
    private weak var prompts: PromptService?
    private weak var timeline: TimelineService?
    /// The last follow-up sent to each tab, which is how a queued one is named to the store.
    private var followUps: [UUID: UUID] = [:]

    init(store: SessionStore, prompts: PromptService, timeline: TimelineService) {
        self.store = store
        self.prompts = prompts
        self.timeline = timeline
    }

    // MARK: The tab

    func isGuidedTab(_ id: UUID) -> Bool { guidedSession(id).map { !$0.isSwarmWorker } ?? false }
    func isGuidedWorker(_ id: UUID) -> Bool { guidedSession(id)?.isSwarmWorker ?? false }

    private func guidedSession(_ id: UUID) -> Session? {
        guard let store, let session = store.session(for: id),
              store.preferences?.isGuided(project: session.workingDirectory) ?? false else { return nil }
        return session
    }

    /// From where the agent works first, as the guide hooks do, so a worktree with its own brief is
    /// held to that one. A worktree outside the project with none falls back to the project's. Never
    /// above the project, where a brief is some other project's.
    func projectRoot(of id: UUID) -> URL? {
        guard let session = store?.session(for: id) else { return nil }
        return GuideProject.locate(from: URL(fileURLWithPath: session.transcriptDirectory, isDirectory: true),
                                   ceiling: URL(fileURLWithPath: session.workingDirectory, isDirectory: true))?.root
    }

    func agent(of id: UUID) -> AgentID? { store?.agent(of: id) }
    func isIdle(_ id: UUID) -> Bool { store?.status(for: id)?.activity == .idle }

    // MARK: The last reply

    func lastReply(of id: UUID) async -> String? {
        let page = await timeline?.page(session: id, agent: nil, anchor: .latest, limit: TimelineLimits.defaultLimit)
        guard case .success(let page)? = page else { return nil }
        return Self.closingReply(in: page.items)
    }

    /// The reply the turn ended on; nil when a tool call or an error follows it. Such a turn was cut
    /// short, and for agy this is the only sign that the person pressed Esc.
    static func closingReply(in items: [TimelineItem]) -> String? {
        guard let reply = SpokenText.lastReply(in: items),
              let last = items.lastIndex(where: { $0.kind == .assistantText }),
              !items[(last + 1)...].contains(where: {
                  $0.kind == .toolCall || $0.kind == .toolResult || ($0.kind == .systemNotice && $0.body.isError)
              })
        else { return nil }
        return reply
    }

    // MARK: Whose turn it is

    /// The end of a transcript, or nil when it cannot be opened. A seam, like `PromptService.tail`.
    var transcript: @Sendable (URL) -> [SourceLine]? = { TranscriptPager.page(url: $0, anchor: .latest, limit: 1024)?.lines }

    func turnOrigin(of id: UUID) async -> TurnOrigin? {
        guard case .file(let agent, let url)? = store?.timelineSource(of: id) else { return nil }
        let transcript = self.transcript
        return await Task.detached(priority: .utility) { transcript(url).map { Self.origin(in: $0, agent: agent) } }.value
    }

    nonisolated static func origin(in lines: [SourceLine], agent: AgentID) -> TurnOrigin {
        var hasFollowUp = false
        for line in lines.reversed() {
            for item in agent.timelineItems(inLine: line.text, at: line.offset).reversed() where item.kind == .userTurn {
                if item.body.text.hasPrefix(GuideGate.followUpPrefix) {
                    hasFollowUp = true
                } else if isThePersons(item.body.text, record: line.text, agent: agent) {
                    return TurnOrigin(person: item.id, hasFollowUp: hasFollowUp)
                }
            }
        }
        return TurnOrigin(person: nil, hasFollowUp: hasFollowUp)
    }

    /// Whether a message the agent was given is one the person sent. The timeline calls every one a
    /// user turn, which is right for a reader; here each of the others would start a new count.
    private nonisolated static func isThePersons(_ text: String, record: String, agent: AgentID) -> Bool {
        // Flight Deck's own nudges, after an interrupted turn or a move.
        if text == "Keep going" || text.hasPrefix("Keep going. Flight Deck just moved ") { return false }
        // What Flight Deck types into a tab with no inbox of its own, and a quiet swarm agent's nudge.
        if text.hasPrefix(DeliveryPlanner.noticePrefix) || text.hasPrefix(LeaseKeeper.nudgePrefix) { return false }
        // What a harness writes in the person's name is tagged. A person's message that opens with a tag
        // only costs a redirect.
        if text.hasPrefix("<") { return false }
        guard agent == .claude else { return true }
        // Written for the gate's own Escape too, so counting it would undo every dismissal.
        if text.hasPrefix("[Request interrupted by user") { return false }
        // Claude says who sent each message: `human`, `task-notification` and others. Older ones do not.
        let fields = (try? JSONSerialization.jsonObject(with: Data(record.utf8))) as? [String: Any]
        let origin = fields?["origin"] ?? (fields?["attachment"] as? [String: Any])?["origin"]
        return ((origin as? [String: Any])?["kind"] as? String).map { $0 == "human" } ?? true
    }

    // MARK: Dialogs

    /// Not one read off the screen: those are the agent's menus and sign-ins, opened by the person.
    func openCall(of id: UUID) -> String? {
        guard let store, let call = store.openPromptCalls[id], !ScreenPromptID.isScreenDerived(call),
              store.agent(of: id) != .codex || store.codexAsksQuestion(call, in: id) else { return nil }
        return call
    }

    func openPrompt(of id: UUID) -> OpenPrompt? {
        guard case .success(let open)? = prompts?.openPrompt(inSession: id) else { return nil }
        return open
    }

    func pendingCalls(for open: OpenPrompt, in id: UUID) -> [PendingToolCall] {
        prompts?.pendingCalls(for: open, inSession: id) ?? []
    }

    /// Through the phone's path, which derives the dialog again and refuses any other call. Not
    /// `SessionStore.abortPrompt` for a question: that one is for a dialog this Mac cannot name, and
    /// refuses the rest.
    func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in id: UUID) -> Bool {
        guard let store, let prompts else { return false }
        let result = prompts.answer(session: id, agent: store.openPromptAgents[id], call: open.callID,
                                    answer: answer, token: UUID())
        if case .success = result { return true }
        return false
    }

    func dialogReleased(_ id: UUID) { store?.deliverHeldNotification(for: id) }

    // MARK: Follow-ups

    func hasQueuedPrompt(_ id: UUID) -> Bool { store?.hasQueuedPrompt(for: id) ?? false }

    func submitFollowUp(_ text: String, to id: UUID) -> Bool {
        let token = UUID()
        switch store?.submitPrompt(text, token: token, to: id) {
        case .sent?, .queued?:
            followUps[id] = token
            return true
        default:
            return false
        }
    }

    func withdrawFollowUp(from id: UUID) -> Bool {
        guard let token = followUps[id], store?.withdrawUntypedPrompt(token, from: id) == true else { return false }
        followUps[id] = nil
        return true
    }
}
