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
    /// held to that one. A worktree outside the project with none falls back to the project's.
    func projectRoot(of id: UUID) -> URL? {
        guard let session = store?.session(for: id) else { return nil }
        return [session.transcriptDirectory, session.workingDirectory].lazy
            .compactMap { GuideProject.locate(from: URL(fileURLWithPath: $0, isDirectory: true)) }.first?.root
    }

    func agent(of id: UUID) -> AgentID? { store?.agent(of: id) }
    func isIdle(_ id: UUID) -> Bool { store?.status(for: id)?.activity == .idle }

    // MARK: The last reply

    func lastReply(of id: UUID) async -> String? {
        await latestItems(of: id, limit: TimelineLimits.defaultLimit).flatMap(Self.closingReply)
    }

    private func latestItems(of id: UUID, limit: Int) async -> [TimelineItem]? {
        let page = await timeline?.page(session: id, agent: nil, anchor: .latest, limit: limit)
        guard case .success(let page)? = page else { return nil }
        return page.items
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

    func turnAnswersFollowUp(_ id: UUID) async -> Bool? {
        await latestItems(of: id, limit: TimelineLimits.maxLimit)?.last { $0.kind == .userTurn }
            .map { $0.body.text.hasPrefix(GuideGate.followUpPrefix) }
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

    func isFollowUpQueued(_ id: UUID) -> Bool {
        followUps[id].map { store?.isPromptQueued($0, for: id) ?? false } ?? false
    }

    func withdrawFollowUp(from id: UUID) -> Bool {
        guard let token = followUps[id], store?.withdrawUntypedPrompt(token, from: id) == true else { return false }
        followUps[id] = nil
        return true
    }
}
