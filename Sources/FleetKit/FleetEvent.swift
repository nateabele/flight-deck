import Foundation

/// Who changed a title. Carried because the desktop and the client want it for different
/// reasons and a diff cannot supply it: a user rename and an agent's self-rename produce
/// an identical `title` field and are different facts. Slice 3 decides notification
/// eligibility from this; the timeline will show it.
public enum RenameOrigin: String, Equatable, Sendable {
    /// The user typed it, on either machine.
    case user
    /// The agent renamed its own conversation and the sidebar followed.
    case agent
}

/// One change to the fleet, as it goes on the wire.
///
/// An enum of intents rather than a diff, for the reason the spec gives in §5: a diff
/// carries the outcome and loses why it happened, and `renamed(origin:)` is the case that
/// makes that concrete. The replay ring simply *is* this log.
public enum FleetEvent: Equatable, Sendable {
    case projectAdded(WireProject, at: Int)
    case projectRemoved(id: UUID)
    case projectCollapsed(id: UUID, isCollapsed: Bool)
    case projectsReordered(order: [UUID])
    /// The whole intake list for one project, replacing the previous one (nil: Flight Control
    /// turned off there). Sent only to peers that advertise `FleetCapability.flightControl`:
    /// an older phone's decoder throws on an unknown tag and would drop the socket.
    case projectIntakes(project: UUID, intakes: [WireIntakeSummary]?)
    /// One project's swarm, replacing the previous one (nil: no swarm, or it stopped). Sent only
    /// to peers that advertise `FleetCapability.swarm`, for the reason `projectIntakes` gives.
    case projectSwarm(project: UUID, swarm: WireSwarm?)
    /// Every live swarm in one project, oldest first, replacing the previous list (`[]`: none).
    /// Sent only to peers that advertise `FleetCapability.swarms`; every change to it is followed
    /// by a `projectSwarm` carrying the list summed into one, for older phones.
    case projectSwarms(project: UUID, swarms: [WireSwarm])

    case sessionAdded(WireSession, project: UUID, at: Int)
    case sessionRemoved(id: UUID)
    case sessionMoved(id: UUID, project: UUID, at: Int)
    case sessionsReordered(project: UUID, order: [UUID])

    case renamed(id: UUID, title: String, origin: RenameOrigin)
    /// The whole status triple at once, never one field of it. `SessionStatus` is committed
    /// as a unit by `commitStatuses`, and splitting it here would let a client render a
    /// `waitingFor` string against an activity that had already moved on.
    ///
    /// `openPromptCall` rides along for the same reason, and it is the one field here that
    /// can move on its own: a dialog replaced by the next one leaves every other field of
    /// this event identical, which is precisely why nothing used to be sent at all. See
    /// `OpenPromptIdentity`, and `SessionStore.emitActivity`'s third axis.
    ///
    /// `answerless` is a field of `SessionStatus` itself, unlike the two above, so it rides in
    /// the ordinary way: a tick that flips only this — a stuck episode crossing its debounce —
    /// is already a `SessionStatus` change, and reaches here exactly as `waitingFor` moving on
    /// its own would. Defaulted for the same reason `openPromptCall` is: every existing
    /// construction site compiles unchanged.
    ///
    /// `openPrompt` is the dialog `openPromptCall` names, in words, for an agent whose
    /// transcript cannot carry it (`WireOpenPrompt`). It rides HERE rather than on an event of
    /// its own so a supersede moves the id and the words in one fold: two events would leave a
    /// window in which a phone held the new id beside the old dialog's words.
    case activityChanged(id: UUID, activity: String?, waitingFor: String?,
                         subagentCount: Int, hasBackgroundWork: Bool,
                         openPromptCall: OpenPromptIdentity = .unreported,
                         answerless: Bool = false,
                         subagents: [WireSubagent]? = nil,
                         openPromptAgent: String? = nil,
                         openPrompt: WireOpenPrompt? = nil)
    case unreadChanged(id: UUID, isUnread: Bool)

    /// This session's last turn died on an API error, or a newer record cleared it.
    ///
    /// Its own case rather than a seventh parameter on `activityChanged`, and for
    /// `unreadChanged`'s reasons: it arrives on the transcript watcher's cadence rather than
    /// `commitStatuses`', and it clears on an entirely different trigger. Folding it into the
    /// status triple would tie two things that move independently.
    ///
    /// `nil` clears. There is no separate "cleared" case, so a client cannot forget to handle it.
    case apiErrorChanged(id: UUID, error: SessionAPIError?)

    /// This session's cloud machines or budget changed structurally, or its spend baseline was
    /// re-anchored (see `WireSessionCloud`). `nil` clears: the session has no machine left.
    /// Sent only to peers that advertise `FleetCapability.cloud`: an older phone's decoder
    /// throws on an unknown tag.
    case sessionCloudChanged(id: UUID, cloud: WireSessionCloud?)

    /// This session's conversation started or finished moving to another account or project
    /// (`WireSession.moving`). `nil` clears. Sent only to peers that advertise
    /// `FleetCapability.moving`: an older phone's decoder throws on an unknown tag.
    case sessionMovingChanged(id: UUID, moving: String?)

    /// A paired host's `host ls` row changed: its status (online, reclaiming, offline, …),
    /// detail or interruption notice. The whole row, so a `flightdeck tail` consumer needs no
    /// second call to act on it. Not fleet state: no snapshot holds hosts, so it folds into
    /// nothing (`FleetSnapshot.apply`). Sent only to peers that advertise
    /// `FleetCapability.hosts`, for `sessionCloudChanged`'s reason.
    case hostChanged(WireHost)

    /// The bookmarks list changed. The whole list, for `projectSwarms`' reason: it is short, and
    /// its order and expiry move together. Sent only to peers that advertise
    /// `FleetCapability.bookmarks`, for `sessionCloudChanged`'s reason.
    case bookmarksChanged([WireBookmark])

    /// A plan gate opened, changed subject, or closed on this session.
    ///
    /// Without this case, `planGate` was a field the projection oracle could see
    /// (`FleetProjection.snapshot(of:planGates:)`) that no event could ever produce — the
    /// event-fold mirror and the oracle disagreed by construction the moment any gate was
    /// open, which is exactly the class of bug `promptExpired` exists to prevent on the other
    /// side of this same feature. `nil` closes the gate; a non-nil value with a new `callID`
    /// is a fresh gate superseding whatever was open before.
    case planGateChanged(id: UUID, gate: WirePlanGate?)

    /// A prompt this Mac accepted from a phone, and then never typed.
    ///
    /// `submitPrompt` answers `.queued` when the tab's input box is busy, and the queue is
    /// bounded — `phonePromptWindow` — because a message surfacing hours later in a
    /// conversation that has moved on is worse than one that did not arrive. That bound is
    /// deliberate. What was missing is this event: the entry was dropped by a filter with
    /// nobody told, so the phone's outbox row sat at "Waiting for your Mac to type this"
    /// forever, for a message that no longer existed anywhere. The ack said queued and
    /// nothing ever contradicted it.
    ///
    /// Carries the token rather than the text, because the token is what the outbox is keyed
    /// on and the text is already on the phone.
    case promptExpired(id: UUID, token: UUID)

    /// A prompt this Mac accepted from a phone has been typed into the agent.
    ///
    /// Carries the token rather than the text, for the same reason `promptExpired` does: it
    /// is a per-screen outbox notification, not fleet state. Emitted from
    /// `SessionStore.flushPromptQueue`'s `onSent`.
    case promptTyped(id: UUID, token: UUID)
}

extension FleetEvent {
    /// The session this event is about, if any. Used by the replay fold (Task 4) to decide
    /// what a removal makes redundant.
    var sessionID: UUID? {
        switch self {
        case .sessionAdded(let s, _, _): return s.id
        case .sessionRemoved(let id), .sessionMoved(let id, _, _),
             .renamed(let id, _, _), .activityChanged(let id, _, _, _, _, _, _, _, _, _),
             .unreadChanged(let id, _), .planGateChanged(let id, _),
             .promptExpired(let id, _), .promptTyped(let id, _), .apiErrorChanged(let id, _),
             .sessionCloudChanged(let id, _), .sessionMovingChanged(let id, _):
            return id
        case .projectAdded, .projectRemoved, .projectCollapsed,
             .projectsReordered, .sessionsReordered, .projectIntakes, .projectSwarm, .projectSwarms, .hostChanged,
             .bookmarksChanged:
            return nil
        }
    }

    /// The project this event is about, if any.
    var projectID: UUID? {
        switch self {
        case .projectAdded(let p, _): return p.id
        case .projectRemoved(let id), .projectCollapsed(let id, _),
             .sessionsReordered(let id, _), .projectIntakes(let id, _), .projectSwarm(let id, _),
             .projectSwarms(let id, _):
            return id
        case .sessionAdded, .sessionRemoved, .sessionMoved, .projectsReordered,
             .renamed, .activityChanged, .unreadChanged, .planGateChanged, .promptExpired,
             .promptTyped, .apiErrorChanged, .sessionCloudChanged, .sessionMovingChanged, .hostChanged, .bookmarksChanged:
            return nil
        }
    }
}
