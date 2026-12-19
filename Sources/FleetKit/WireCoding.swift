import Foundation

/// The type tags that appear as `"t"` on the wire. Spelled out as a table rather than
/// derived from the case names, because a case rename must not silently become a protocol
/// break — changing a wire tag has to be a deliberate edit to this file.
enum FleetEventTag: String, Codable {
    case projectAdded = "project.added"
    case projectRemoved = "project.removed"
    case projectCollapsed = "project.collapsed"
    case projectsReordered = "projects.reordered"
    case projectIntakes = "project.intakes"
    case projectSwarm = "project.swarm"
    case projectSwarms = "project.swarms"
    case sessionAdded = "session.added"
    case sessionRemoved = "session.removed"
    case sessionMoved = "session.moved"
    case sessionsReordered = "sessions.reordered"
    case renamed = "session.renamed"
    case activityChanged = "session.activity"
    case unreadChanged = "session.unread"
    case planGateChanged = "session.planGate"
    case promptExpired = "prompt.expired"
    case promptTyped = "prompt.typed"
    case apiErrorChanged = "session.apiError"
    case sessionCloudChanged = "session.cloud"
    case sessionMovingChanged = "session.moving"
    case hostChanged = "host.changed"
    case bookmarksChanged = "bookmarks.changed"
}

extension FleetEvent: Codable {
    enum CodingKeys: String, CodingKey {
        case t, id, at, order, title, origin, token
        case project, session, projectId
        case activity, waitingFor, subagentCount, isUnread, isCollapsed, hasBackgroundWork
        case gate
        case openPromptCall
        case apiError
        case answerless
        case intakes, swarm, swarms
        case subagents, openPromptAgent
        case openPrompt
        case cloud, moving
        case host
        case bookmarks
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .projectAdded(let project, let at):
            try c.encode(FleetEventTag.projectAdded, forKey: .t)
            try c.encode(project, forKey: .project)
            try c.encode(at, forKey: .at)
        case .projectRemoved(let id):
            try c.encode(FleetEventTag.projectRemoved, forKey: .t)
            try c.encode(id, forKey: .id)
        case .projectCollapsed(let id, let isCollapsed):
            try c.encode(FleetEventTag.projectCollapsed, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(isCollapsed, forKey: .isCollapsed)
        case .projectsReordered(let order):
            try c.encode(FleetEventTag.projectsReordered, forKey: .t)
            try c.encode(order, forKey: .order)
        case .sessionAdded(let session, let project, let at):
            try c.encode(FleetEventTag.sessionAdded, forKey: .t)
            try c.encode(session, forKey: .session)
            try c.encode(project, forKey: .projectId)
            try c.encode(at, forKey: .at)
        case .sessionRemoved(let id):
            try c.encode(FleetEventTag.sessionRemoved, forKey: .t)
            try c.encode(id, forKey: .id)
        case .sessionMoved(let id, let project, let at):
            try c.encode(FleetEventTag.sessionMoved, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(project, forKey: .projectId)
            try c.encode(at, forKey: .at)
        case .sessionsReordered(let project, let order):
            try c.encode(FleetEventTag.sessionsReordered, forKey: .t)
            try c.encode(project, forKey: .projectId)
            try c.encode(order, forKey: .order)
        case .renamed(let id, let title, let origin):
            try c.encode(FleetEventTag.renamed, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(title, forKey: .title)
            try c.encode(origin, forKey: .origin)
        case .activityChanged(let id, let activity, let waitingFor, let subagentCount,
                              let hasBackgroundWork, let openPromptCall, let answerless,
                              let subagents, let openPromptAgent, let openPrompt):
            try c.encode(FleetEventTag.activityChanged, forKey: .t)
            try c.encode(id, forKey: .id)
            // `encode` not `encodeIfPresent`: an absent key and an explicit null are the
            // same to a decoder here, but a packet dump that shows `"activity": null` says
            // "no agent process" out loud, and this is the field most likely to be
            // misread as "idle".
            try c.encode(activity, forKey: .activity)
            try c.encodeIfPresent(waitingFor, forKey: .waitingFor)
            try c.encode(subagentCount, forKey: .subagentCount)
            try c.encode(hasBackgroundWork, forKey: .hasBackgroundWork)
            // Writes the key even when it is null — see `OpenPromptIdentity`. A dump that
            // shows `"openPromptCall": null` beside `"activity": "waiting"` is this Mac
            // saying it is blocked on something it cannot name, which is a real state and the
            // one report 4 was.
            try c.encode(openPromptCall, forKey: .openPromptCall)
            try c.encode(answerless, forKey: .answerless)
            // `encodeIfPresent`: nil is "this Mac does not model subagents", and an older
            // phone must see exactly the bytes it always has for such a session.
            try c.encodeIfPresent(subagents, forKey: .subagents)
            try c.encodeIfPresent(openPromptAgent, forKey: .openPromptAgent)
            // Absent, not `null`, for every claude tab: see `WireSession.openPrompt`.
            try c.encodeIfPresent(openPrompt, forKey: .openPrompt)
        case .unreadChanged(let id, let isUnread):
            try c.encode(FleetEventTag.unreadChanged, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(isUnread, forKey: .isUnread)
        case .planGateChanged(let id, let gate):
            try c.encode(FleetEventTag.planGateChanged, forKey: .t)
            try c.encode(id, forKey: .id)
            // Absent, not `null`: a decoder on an older build that has never heard of this
            // key must see exactly what it would from a Mac that predates the case entirely.
            try c.encodeIfPresent(gate, forKey: .gate)
        case .promptExpired(let id, let token):
            try c.encode(FleetEventTag.promptExpired, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
        case .promptTyped(let id, let token):
            try c.encode(FleetEventTag.promptTyped, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
        case .apiErrorChanged(let id, let error):
            try c.encode(FleetEventTag.apiErrorChanged, forKey: .t)
            try c.encode(id, forKey: .id)
            // Absent, not `null`, matching `planGateChanged` directly above: a decoder that has
            // never heard of this key must see what a Mac predating the case entirely would send.
            try c.encodeIfPresent(error, forKey: .apiError)
        case .sessionCloudChanged(let id, let cloud):
            try c.encode(FleetEventTag.sessionCloudChanged, forKey: .t)
            try c.encode(id, forKey: .id)
            // Absent, not `null`, for nil: the `apiErrorChanged` rule.
            try c.encodeIfPresent(cloud, forKey: .cloud)
        case .sessionMovingChanged(let id, let moving):
            try c.encode(FleetEventTag.sessionMovingChanged, forKey: .t)
            try c.encode(id, forKey: .id)
            // Absent, not `null`, for nil: the `apiErrorChanged` rule.
            try c.encodeIfPresent(moving, forKey: .moving)
        case .projectIntakes(let project, let intakes):
            try c.encode(FleetEventTag.projectIntakes, forKey: .t)
            try c.encode(project, forKey: .project)
            // Absent, not `null`, for nil — see `WireProject.intakes`.
            try c.encodeIfPresent(intakes, forKey: .intakes)
        case .projectSwarm(let project, let swarm):
            try c.encode(FleetEventTag.projectSwarm, forKey: .t)
            try c.encode(project, forKey: .project)
            // Absent, not `null`, for nil — the `projectIntakes` rule.
            try c.encodeIfPresent(swarm, forKey: .swarm)
        case .projectSwarms(let project, let swarms):
            try c.encode(FleetEventTag.projectSwarms, forKey: .t)
            try c.encode(project, forKey: .project)
            try c.encode(swarms, forKey: .swarms)
        case .hostChanged(let host):
            try c.encode(FleetEventTag.hostChanged, forKey: .t)
            try c.encode(host, forKey: .host)
        case .bookmarksChanged(let bookmarks):
            try c.encode(FleetEventTag.bookmarksChanged, forKey: .t)
            try c.encode(bookmarks, forKey: .bookmarks)
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(FleetEventTag.self, forKey: .t) {
        case .projectAdded:
            self = .projectAdded(try c.decode(WireProject.self, forKey: .project),
                                 at: try c.decode(Int.self, forKey: .at))
        case .projectRemoved:
            self = .projectRemoved(id: try c.decode(UUID.self, forKey: .id))
        case .projectCollapsed:
            self = .projectCollapsed(id: try c.decode(UUID.self, forKey: .id),
                                     isCollapsed: try c.decode(Bool.self, forKey: .isCollapsed))
        case .projectIntakes:
            self = .projectIntakes(project: try c.decode(UUID.self, forKey: .project),
                                   intakes: try c.decodeIfPresent([WireIntakeSummary].self, forKey: .intakes))
        case .projectSwarm:
            self = .projectSwarm(project: try c.decode(UUID.self, forKey: .project),
                                 swarm: try c.decodeIfPresent(WireSwarm.self, forKey: .swarm))
        case .projectSwarms:
            self = .projectSwarms(project: try c.decode(UUID.self, forKey: .project),
                                  swarms: try c.decode([WireSwarm].self, forKey: .swarms))
        case .projectsReordered:
            self = .projectsReordered(order: try c.decode([UUID].self, forKey: .order))
        case .sessionAdded:
            self = .sessionAdded(try c.decode(WireSession.self, forKey: .session),
                                 project: try c.decode(UUID.self, forKey: .projectId),
                                 at: try c.decode(Int.self, forKey: .at))
        case .sessionRemoved:
            self = .sessionRemoved(id: try c.decode(UUID.self, forKey: .id))
        case .sessionMoved:
            self = .sessionMoved(id: try c.decode(UUID.self, forKey: .id),
                                 project: try c.decode(UUID.self, forKey: .projectId),
                                 at: try c.decode(Int.self, forKey: .at))
        case .sessionsReordered:
            self = .sessionsReordered(project: try c.decode(UUID.self, forKey: .projectId),
                                      order: try c.decode([UUID].self, forKey: .order))
        case .renamed:
            self = .renamed(id: try c.decode(UUID.self, forKey: .id),
                            title: try c.decode(String.self, forKey: .title),
                            origin: try c.decode(RenameOrigin.self, forKey: .origin))
        case .activityChanged:
            self = .activityChanged(
                id: try c.decode(UUID.self, forKey: .id),
                activity: try c.decodeIfPresent(String.self, forKey: .activity),
                waitingFor: try c.decodeIfPresent(String.self, forKey: .waitingFor),
                subagentCount: try c.decode(Int.self, forKey: .subagentCount),
                hasBackgroundWork: try c.decodeIfPresent(
                    Bool.self, forKey: .hasBackgroundWork) ?? false,
                openPromptCall: try c.decode(OpenPromptIdentity.self, forKey: .openPromptCall),
                answerless: try c.decodeIfPresent(Bool.self, forKey: .answerless) ?? false,
                // Absent from an older Mac, and kept nil: see `WireSession.subagents`.
                subagents: try c.decodeIfPresent([WireSubagent].self, forKey: .subagents),
                openPromptAgent: try c.decodeIfPresent(String.self, forKey: .openPromptAgent),
                // `try?` for `WireSession.openPrompt`'s reason: one unreadable dialog costs one
                // card, never the event — and a dropped event is a session frozen in its last state.
                openPrompt: try? c.decodeIfPresent(WireOpenPrompt.self, forKey: .openPrompt)
            )
        case .unreadChanged:
            self = .unreadChanged(id: try c.decode(UUID.self, forKey: .id),
                                  isUnread: try c.decode(Bool.self, forKey: .isUnread))
        case .planGateChanged:
            self = .planGateChanged(
                id: try c.decode(UUID.self, forKey: .id),
                gate: try c.decodeIfPresent(WirePlanGate.self, forKey: .gate)
            )
        case .promptExpired:
            self = .promptExpired(id: try c.decode(UUID.self, forKey: .id),
                                  token: try c.decode(UUID.self, forKey: .token))
        case .promptTyped:
            self = .promptTyped(id: try c.decode(UUID.self, forKey: .id),
                                token: try c.decode(UUID.self, forKey: .token))
        case .apiErrorChanged:
            self = .apiErrorChanged(
                id: try c.decode(UUID.self, forKey: .id),
                error: try c.decodeIfPresent(SessionAPIError.self, forKey: .apiError))
        case .sessionCloudChanged:
            self = .sessionCloudChanged(
                id: try c.decode(UUID.self, forKey: .id),
                cloud: try c.decodeIfPresent(WireSessionCloud.self, forKey: .cloud))
        case .sessionMovingChanged:
            self = .sessionMovingChanged(
                id: try c.decode(UUID.self, forKey: .id),
                moving: try c.decodeIfPresent(String.self, forKey: .moving))
        case .hostChanged:
            self = .hostChanged(try c.decode(WireHost.self, forKey: .host))
        case .bookmarksChanged:
            self = .bookmarksChanged(try c.decode([WireBookmark].self, forKey: .bookmarks))
        }
    }
}

extension RenameOrigin: Codable {}
