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
