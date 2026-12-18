import Foundation

// The tower's wire: what the phone (or any caller) says to the Mac-side tower and what comes
// back. Kept in FleetKit so the phone compiles the same types the Mac serves; a hand-copied
// shape on each side is how a renamed key silently turns every reply into "nothing happened".

/// What was last read aloud, so "answer that" resolves without the model guessing which session.
public struct TowerReadRef: Codable, Sendable, Equatable {
    public var session: UUID
    public var callID: String?
    public init(session: UUID, callID: String? = nil) {
        self.session = session
        self.callID = callID
    }
}

public struct TowerRequest: Codable, Sendable, Equatable {
    public var text: String
    /// Identifies this utterance so a retried request is not carried out twice.
    public var token: UUID
    /// The session on screen.
    public var selected: UUID?
    public var lastRead: TowerReadRef?
    /// Answers a `TowerReply.pending`: the yes to an action that waited for one.
    public var confirm: UUID?
    public init(text: String, token: UUID, selected: UUID? = nil, lastRead: TowerReadRef? = nil,
                confirm: UUID? = nil) {
        self.text = text
        self.token = token
        self.selected = selected
        self.lastRead = lastRead
        self.confirm = confirm
    }
}

extension TowerRequest {
    /// A `confirm` that names no pending id: "yes to what you just held back". For a caller that
    /// cannot remember the id between one utterance and the next, which is the CLI: each
    /// `flightdeck tower` is its own process. The Mac honours it only for a hold made in the
    /// last two minutes by the request just before it (any other request drops the hold), so a
    /// yes cannot land on something the person has moved on from.
    /// The zero UUID because a random one can never be it.
    public static let latestPending = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}

/// One action carried out: the session it touched and a short phrase for the screen.
public struct TowerDone: Codable, Sendable, Equatable {
    public var session: UUID?
    public var line: String
    public init(session: UUID?, line: String) {
        self.session = session
        self.line = line
    }
}

/// An action held back until the person says yes.
public struct TowerPending: Codable, Sendable, Equatable {
    public var id: UUID
    public var session: UUID
    public var line: String
    public init(id: UUID, session: UUID, line: String) {
        self.id = id
        self.session = session
        self.line = line
    }
}

public struct TowerReply: Codable, Sendable, Equatable {
    public var say: String
    public var done: [TowerDone]
    public var pending: TowerPending?
    /// The tower asked a question instead of acting.
    public var asking: Bool
    /// "model_unavailable" (also a request past its deadline), "busy", "bad_reply", or nil.
    public var errorCode: String?
    public init(say: String, done: [TowerDone] = [], pending: TowerPending? = nil, asking: Bool = false,
                errorCode: String? = nil) {
        self.say = say
        self.done = done
        self.pending = pending
        self.asking = asking
        self.errorCode = errorCode
    }
}

/// How a prompt reaches a busy session.
public enum TowerPromptMode: String, Codable, Sendable {
    case now, redirect, wait
}
