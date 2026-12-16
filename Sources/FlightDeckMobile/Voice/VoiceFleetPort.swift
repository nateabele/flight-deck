import FleetKit
import Foundation

/// Everything voice mode needs from the fleet, as a protocol so voice code is tested with a
/// fake instead of a socket. `FleetModel` is the only real conformer.
@MainActor protocol VoiceFleetPort: AnyObject {
    var voiceSessions: [WireSession] { get }          // FleetModel's current session list
    var isConnected: Bool { get }
    var onSessionsChanged: ((_ previous: [WireSession]?, _ next: [WireSession]) -> Void)? { get set }
    var onPromptTyped: ((_ session: UUID, _ token: UUID) -> Void)? { get set }
    var onPromptExpired: ((_ session: UUID, _ token: UUID) -> Void)? { get set }
    func sendPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void)
    func answerPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void)
    func interrupt(_ id: UUID, then completion: @escaping (Result<Void, FleetRequestError>) -> Void)
    /// One freshly fetched latest page (oldest first), even when a timeline model is open.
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
        // **Always fetched, never the open timeline model's feed.** Voice asks at busy -> idle,
        // the same instant the timeline screen's own `loadNewer()` leaves, so that feed holds
        // the user's turn and not yet the reply: every reply was read as "replied with code".
        // A model whose screen is closed is staler still and would read an old reply.
        timelinePage(.timeline(session: session, anchor: .latest, limit: TimelineLimits.defaultLimit)) {
            completion($0.map(\.items))
        }
    }

    func openPrompt(for session: UUID) -> OpenPrompt? {
        vetoed(timelineModels[session]?.blockedPrompt, for: session)
    }

    /// Cheapest source first: a live timeline model already ran the open-call rule; else the
    /// Mac's own words when the session carries them (`WireOpenPrompt`, for agents whose
    /// transcript cannot); else one latest page and the same rule (`OpenPrompt.find`) the
    /// timeline model would run, with the session's agent and activity.
    ///
    /// **Every source goes through the Mac's veto**, the one the timeline card applies
    /// (`SessionTimelineModel.shown`): a page fetched a beat ago, or a timeline model whose
    /// status inputs lag the snapshot, can still name a dialog the Mac has left, and voice would
    /// then ask "Allow?" about a command nobody is being asked about. The veto reads the
    /// session's `openPromptCall` when the answer is ready, not when it was asked for.
    func fetchOpenPrompt(for session: UUID, then completion: @escaping (OpenPrompt?) -> Void) {
        if let model = timelineModels[session] { return completion(vetoed(model.blockedPrompt, for: session)) }
        guard let wire = voiceSessions.first(where: { $0.id == session }) else { return completion(nil) }
        if let open = wire.openPrompt?.prompt { return completion(vetoed(open, for: session)) }
        latestItems(for: session) { [weak self] result in
            let derived = (try? result.get()).flatMap {
                OpenPrompt.find(in: $0, agent: wire.agent, activity: wire.activity,
                                named: wire.openPromptCall.callID)
            }
            completion(self?.vetoed(derived, for: session))
        }
    }

    /// `derived`, unless the session's `openPromptCall` says the Mac has moved past it. A
    /// session no longer in the fleet has nothing open.
    private func vetoed(_ derived: OpenPrompt?, for session: UUID) -> OpenPrompt? {
        guard let wire = voiceSessions.first(where: { $0.id == session }) else { return nil }
        return SessionTimelineModel.shown(derived: derived, call: wire.openPromptCall)
    }
}
