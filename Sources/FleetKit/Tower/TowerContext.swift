import Foundation

/// What the model sees on every turn. Handles (`s1`...) stand in for session ids so the model
/// never has to copy a UUID, and cannot name a session that is not in this list.
public struct TowerContext: Encodable, Equatable, Sendable {
    public struct Entry: Encodable, Equatable, Sendable {
        public var handle: String
        public var name: String
        public var project: String
        public var agent: String
        public var status: String
        /// What the session is waiting on ("permission", "question", "plan"), if anything.
        public var open: String?
        public var selected: Bool
        public init(handle: String, name: String, project: String, agent: String, status: String,
                    open: String?, selected: Bool) {
            self.handle = handle
            self.name = name
            self.project = project
            self.agent = agent
            self.status = status
            self.open = open
            self.selected = selected
        }
    }

    public var sessions: [Entry]
    /// The tower conversation, "you: ..." / "tower: ...".
    public var recent: [String]
    /// Handle and kind of what was last read aloud.
    public var lastRead: String?
    public var projects: [String]

    public init(sessions: [Entry], recent: [String], lastRead: String?, projects: [String]) {
        self.sessions = sessions
        self.recent = recent
        self.lastRead = lastRead
        self.projects = projects
    }
}

extension TowerContext {
    /// The model's view of `view`: handles, names, projects, agents, status and what each session
    /// waits on. Built only from the fleet snapshot, never from a transcript: an agent's words
    /// can carry instructions, and only the person's words may cause actions (spec §5.3). The
    /// one piece of dialog text it carries is what an open permission would do, which is what
    /// the screen shows and what a spoken "allow it" is about.
    public init(view: TowerFleetView, selected: UUID?, recent: [String], lastRead: TowerReadRef?) {
        let sessions = view.sessions.map { s in
            Entry(handle: s.handle, name: s.name, project: s.project, agent: s.agent, status: s.activity,
                  open: Self.open(s), selected: s.id == selected)
        }
        var read: String?
        if let ref = lastRead, let s = view.sessions.first(where: { $0.id == ref.session }) {
            read = "\(s.handle) \(Self.kind(of: ref.callID, in: s))"
        }
        // Projects with sessions first, in sidebar order, then any the view lists on its own.
        var projects: [String] = []
        for p in view.sessions.map(\.project) + view.projects where !p.isEmpty && !projects.contains(p) {
            projects.append(p)
        }
        self.init(sessions: sessions, recent: recent, lastRead: read, projects: projects)
    }

    private static func open(_ s: TowerFleetView.Session) -> String? {
        // A plan first: it is what "approve it" means while one is open.
        if s.planCall != nil { return "plan" }
        guard s.openCall != nil else { return nil }
        if s.isPermission {
            guard let what = s.requestSummary, !what.isEmpty else { return "permission" }
            return "permission: \(what)"
        }
        guard !s.optionLabels.isEmpty else { return "question" }
        return "question: " + s.optionLabels.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: ", ")
    }

    /// What a read-aloud call was, so "allow it" and "answer that" find it by handle.
    private static func kind(of call: String?, in s: TowerFleetView.Session) -> String {
        guard let call else { return "reply" }
        if call == s.planCall { return "plan" }
        if call == s.openCall { return s.isPermission ? "permission" : "question" }
        return "reply"
    }
}
