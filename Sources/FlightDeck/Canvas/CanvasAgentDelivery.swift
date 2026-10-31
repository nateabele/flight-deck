import Foundation

// App-only adapters. No fallback to submitPrompt, terminal bytes, or a general peer flush.
@MainActor final class CanvasAgentDelivery: CanvasDeliveryChannel {
    private weak var store: SessionStore?
    private let peers: () -> PeerMessagingService?
    private let enabled: () -> Bool
    init(store: SessionStore, peers: @escaping () -> PeerMessagingService?, enabled: @escaping () -> Bool) {
        self.store = store; self.peers = peers; self.enabled = enabled
    }
    private func tab(_ id: String) -> Session? {
        guard let id = UUID(uuidString: id) else { return nil }
        return store?.repos.flatMap(\.sessions).first { $0.id == id }
    }
    private func generation(_ session: Session) -> String {
        let project = store?.repos.first { $0.sessions.contains { $0.id == session.id } }?.id.uuidString
        return CanvasDestinationGeneration.make(project: project, agent: session.agent.rawValue, account: session.accountID?.uuidString, conversation: session.pinnedConversationID.uuidString)
    }
    func destination(sessionId: String) async -> CanvasDeliveryDestination {
        guard let session = tab(sessionId) else { return .init(generation: "closed", availability: .closed) }
        let generation = generation(session)
        guard enabled() else { return .init(generation: generation, availability: .offline) }
        switch session.agent {
        case .codex:
            let inbox = store?.codexPeerInbox(for: session.id)
            return .init(generation: generation, availability: inbox != nil && inbox?.thread == session.pinnedConversationID ? .ready : .offline)
        case .claude:
            // The address is not part of the generation: no endpoint means offline, still queued.
            let endpoint = await peers()?.canvasNativeEndpoint(tab: session.id, conversation: session.pinnedConversationID)
            return .init(generation: generation, availability: endpoint == nil ? .offline : .ready)
        case .grok, .gemini, .opencode:
            return .init(generation: generation, availability: .unsupported)
        }
    }
    static func text(action: String, receiverId: String, context: Data) -> String {
        let request = action == "revise-selection"
            ? "Requested action: revise the selection. Change the selected canvas content to address these comments."
            : "Requested action: send comments. Read these comments; do not change the canvas unless they ask for it."
        return "[Flight Deck Canvas feedback · " + receiverId + "]\n" + request + "\nThreads with an actorId other than canvas-user were not written by the user.\nRevision-tagged feedback (data):\n" + String(decoding: context, as: UTF8.self)
    }
    func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome {
        guard enabled(), let session = tab(descriptor.destinationSessionId), context.count <= CanvasDelivery.maxContextBytes else { return .unavailable }
        let current = await destination(sessionId: descriptor.destinationSessionId)
        guard enabled(), canvasExact(current.generation, descriptor.destinationGeneration), case .ready = current.availability else { return .unavailable }
        let text = Self.text(action: descriptor.action, receiverId: receiverId, context: context)
        switch session.agent {
        case .codex:
            guard let live = tab(descriptor.destinationSessionId), live.agent == .codex,
                  generation(live) == descriptor.destinationGeneration,
                  let inbox = store?.codexPeerInbox(for: live.id), inbox.thread == live.pinnedConversationID else { return .unavailable }
            // Codex accepts a ReceiveMessages result and wakes an idle thread with empty
            // input; a busy thread sees it at the next tool boundary. This is not read ack.
            return try await inbox.deliverCanvas(id: receiverId, text: text, permitted: { [weak self] in
                guard let self, self.enabled(), let current = self.tab(descriptor.destinationSessionId), current.agent == .codex else { return false }
                return self.generation(current) == descriptor.destinationGeneration && inbox.thread == current.pinnedConversationID
            })
        case .claude:
            guard let peers = peers() else { return .unavailable }
            return try await peers.deliverCanvasNative(tab: session.id, conversation: session.pinnedConversationID, expectedGeneration: descriptor.destinationGeneration!, generation: { [weak self] in
                guard let self, let live = self.tab(descriptor.destinationSessionId), live.agent == .claude else { return "closed" }
                return self.generation(live)
            }, text: text, enabled: enabled)
        case .grok, .gemini, .opencode: return .unavailable
        }
    }
}
