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
}
