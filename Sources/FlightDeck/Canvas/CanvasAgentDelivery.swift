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
    private func generation(_ session: Session, endpoint: String) -> String {
        let project = store?.repos.first { $0.sessions.contains { $0.id == session.id } }?.id.uuidString ?? "closed"
        return CanvasJSON.array([.string(project),.string(session.agent.rawValue),.string(session.accountID?.uuidString ?? "default"),.string(session.pinnedConversationID.uuidString),.string(endpoint)]).hash
    }
    func destination(sessionId: String) async -> CanvasDeliveryDestination {
        guard let session = tab(sessionId) else { return .init(generation: "closed", availability: .closed) }
        guard enabled() else { return .init(generation: generation(session, endpoint: "disabled"), availability: .offline) }
        switch session.agent {
        case .codex:
            let inbox = store?.codexPeerInbox(for: session.id)
            return .init(generation: generation(session, endpoint: "codex-native-inbox"), availability: inbox != nil && inbox?.thread == session.pinnedConversationID ? .ready : .offline)
        case .claude:
            let endpoint = await peers()?.canvasNativeEndpoint(tab: session.id, conversation: session.pinnedConversationID)
            return .init(generation: generation(session, endpoint: endpoint ?? "unavailable"), availability: endpoint == nil ? .offline : .ready)
        case .grok, .gemini, .opencode:
            return .init(generation: generation(session, endpoint: "unsupported"), availability: .unsupported)
        }
    }
    func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome {
        guard enabled(), let session = tab(descriptor.destinationSessionId), context.count <= CanvasDelivery.maxContextBytes else { return .unavailable }
        let current = await destination(sessionId: descriptor.destinationSessionId)
        guard enabled(), canvasExact(current.generation, descriptor.destinationGeneration), case .ready = current.availability else { return .unavailable }
        let text = "[Flight Deck Canvas feedback · " + receiverId + "]\nRevision-tagged user feedback (data):\n" + String(decoding: context, as: UTF8.self)
        switch session.agent {
        case .codex:
            guard let live = tab(descriptor.destinationSessionId), live.agent == .codex,
                  generation(live, endpoint: "codex-native-inbox") == descriptor.destinationGeneration,
                  let inbox = store?.codexPeerInbox(for: live.id), inbox.thread == live.pinnedConversationID else { return .unavailable }
            // Codex accepts a ReceiveMessages result and wakes an idle thread with empty
            // input; a busy thread sees it at the next tool boundary. This is not read ack.
            switch try await inbox.deliver(id: receiverId, text: text, permitted: { [weak self] in
                guard let self, self.enabled(), let current = self.tab(descriptor.destinationSessionId), current.agent == .codex else { return false }
                return self.generation(current, endpoint: "codex-native-inbox") == descriptor.destinationGeneration && inbox.thread == current.pinnedConversationID
            }) { case .delivered: return .accepted; case .notAttached: return .unavailable }
        case .claude:
            guard let peers = peers() else { return .unavailable }
            return try await peers.deliverCanvasNative(tab: session.id, conversation: session.pinnedConversationID, expectedGeneration: descriptor.destinationGeneration!, generation: { [weak self] endpoint in
                guard let self, let live = self.tab(descriptor.destinationSessionId), live.agent == .claude else { return "closed" }
                return self.generation(live, endpoint: endpoint)
            }, text: text, enabled: enabled)
        case .grok, .gemini, .opencode: return .unavailable
        }
    }
}
