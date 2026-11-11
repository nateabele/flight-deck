import FleetKit
import Foundation

/// Everything voice mode needs from the fleet, as a protocol so voice code is tested with a
/// fake instead of a socket. `FleetModel` is the only real conformer.
@MainActor protocol VoiceFleetPort: AnyObject {
    var voiceSessions: [WireSession] { get }          // FleetModel's current session list
    var isConnected: Bool { get }
    var onSessionsChanged: ((_ previous: [WireSession]?, _ next: [WireSession]) -> Void)? { get set }
    var onPromptTyped: ((_ session: UUID, _ token: UUID) -> Void)? { get set }
    func sendPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void)
    func answerPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void)
    func interrupt(_ id: UUID, then completion: @escaping (Result<Void, FleetRequestError>) -> Void)
    /// The live timeline model's items when one exists, else one fetched latest page (oldest first).
    func latestItems(for session: UUID, then completion: @escaping (Result<[TimelineItem], FleetRequestError>) -> Void)
    /// The live timeline model's `blockedPrompt`, else nil.
    func openPrompt(for session: UUID) -> OpenPrompt?
    /// The session's open dialog wherever the phone can find it, for a read-out of a session
    /// nobody opened (spec §4.4). See the `FleetModel` conformance for the order.
    func fetchOpenPrompt(for session: UUID, then completion: @escaping (OpenPrompt?) -> Void)
}

extension FleetModel: VoiceFleetPort {
    var voiceSessions: [WireSession] { fleet.projects.flatMap(\.sessions) }

    func latestItems(
        for session: UUID,
        then completion: @escaping (Result<[TimelineItem], FleetRequestError>) -> Void
    ) {
        if let model = timelineModels[session] {
            return completion(.success(model.feed.items))
        }
        timelinePage(.timeline(session: session, anchor: .latest, limit: TimelineLimits.defaultLimit)) {
            completion($0.map(\.items))
        }
    }

    func openPrompt(for session: UUID) -> OpenPrompt? {
        timelineModels[session]?.blockedPrompt
    }

    /// Cheapest source first: a live timeline model already ran the open-call rule; else the
    /// Mac's own words when the session carries them (`WireOpenPrompt`, for agents whose
    /// transcript cannot); else one latest page and the same rule (`OpenPrompt.find`) the
    /// timeline model would run, with the session's agent and activity.
    func fetchOpenPrompt(for session: UUID, then completion: @escaping (OpenPrompt?) -> Void) {
        if let model = timelineModels[session] { return completion(model.blockedPrompt) }
        guard let wire = voiceSessions.first(where: { $0.id == session }) else { return completion(nil) }
        if let open = wire.openPrompt?.prompt { return completion(open) }
        latestItems(for: session) { result in
            completion((try? result.get()).flatMap {
                OpenPrompt.find(in: $0, agent: wire.agent, activity: wire.activity)
            })
        }
    }
}
