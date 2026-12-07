import Foundation

// `lock.request`: Flight Control's file locks, asked of the Mac over the local control socket by
// the `flightdeck lock` verbs and the agents' hooks. Local only: a phone never sends it, and the
// Mac answers a phone `out_of_scope`.
//
//     op              request                                        reply
//     lock.request    {lock:{op, paths, checkout?, shared?, all?}}   lock {lock:{status, text?, locks}}
//
// `op` is a string, so an op this Mac does not know gets an error reply rather than a dropped
// socket. `status` is `ok`, `held`, `deadlock` or `unmanaged`.

/// One held lock, as `list` and `why` show it.
public struct WireLock: Codable, Equatable, Sendable {
    public var path: String
    public var agent: String
    public var task: String?
    public var session: UUID?
    public var mode: String
    public var since: Date
    public var project: String

    public init(path: String, agent: String, task: String? = nil, session: UUID? = nil,
                mode: String, since: Date, project: String) {
        self.path = path; self.agent = agent; self.task = task; self.session = session
        self.mode = mode; self.since = since; self.project = project
    }
}

/// What the caller asks of the locks: `op` is edit | check | wait | add | release | list | why.
/// `paths` are absolute, except for `check`, whose are relative to `checkout`.
public struct WireLockRequest: Codable, Equatable, Sendable {
    public var op: String
    public var paths: [String]
    public var checkout: String?
    public var shared: Bool?
    public var all: Bool?

    public init(op: String, paths: [String] = [], checkout: String? = nil, shared: Bool? = nil, all: Bool? = nil) {
        self.op = op; self.paths = paths; self.checkout = checkout; self.shared = shared; self.all = all
    }
}

/// The answer: `status` is ok | held | deadlock | unmanaged, `text` the sentence for the agent,
/// and `locks` the locks the answer is about.
public struct WireLockReply: Codable, Equatable, Sendable {
    public var status: String
    public var text: String?
    public var locks: [WireLock]

    public init(status: String, text: String? = nil, locks: [WireLock] = []) {
        self.status = status; self.text = text; self.locks = locks
    }
}
