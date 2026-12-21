import Foundation

// `landing.request`: how an intake's branch reaches main, asked of the Mac over the local control
// socket by `flightdeck landing`. Local only: a phone never sends it, and the Mac answers a phone
// `out_of_scope`. A phone sees a landing through `WireSwarm.landing` instead.
//
//     op                request                                                            reply
//     landing.request   {landing:{op, project?, intake?, tasks?, title?, text?, about?}}   landing {landing:{status, text?, landings}}
//
// `op` is a string, so an op this Mac does not know gets an error reply rather than a dropped
// socket. `status` is `ok`, `refused` or `none`.

/// Where a swarm's landing stands. `stage` is for code and may be one this build does not know;
/// `line` is the sentence to show for it.
public struct WireLanding: Codable, Equatable, Sendable {
    public var stage: String
    public var line: String
    public var wave: Int?
    public var since: Date
    /// The landing has stopped and waits on the person.
    public var needsYou: Bool

    public init(stage: String, line: String, wave: Int? = nil, since: Date, needsYou: Bool) {
        self.stage = stage; self.line = line; self.wave = wave; self.since = since; self.needsYou = needsYou
    }
}

/// What the caller asks of the landings: `op` is status | log | retry | resolved | blame | file | not-ours.
public struct WireLandingRequest: Codable, Equatable, Sendable {
    public var op: String
    public var project: String?
    public var intake: String?
    public var tasks: [String]?
    public var title: String?
    public var text: String?
    /// With an Integrator's answer: the question it answers, as `LandingRun.question` names it. A late
    /// answer to one merge could otherwise put another on main. Only a person may leave it out, and then
    /// means the question that is open.
    public var about: String?

    /// The op names, once, for the Mac's scope check and its service to agree on.
    public enum Op {
        public static let status = "status", log = "log", retry = "retry"
        /// The answers of the project's Integrator tab, or of a person in its place.
        public static let resolved = "resolved", blame = "blame", file = "file", notOurs = "not-ours"
        /// The ops that change nothing. **An op in neither set, an unknown one too, is a write**: a
        /// new op is scoped as one until it is listed here.
        public static let readOps: Set<String> = [status, log]
        /// What only the project's Integrator tab, or a person, may send. Every session passes the scope
        /// check with them, so the Mac's landing service must check which tab it is.
        public static let integratorOps: Set<String> = [resolved, blame, file, notOurs]
    }

    public init(op: String, project: String? = nil, intake: String? = nil, tasks: [String]? = nil,
                title: String? = nil, text: String? = nil, about: String? = nil) {
        self.op = op; self.project = project; self.intake = intake; self.tasks = tasks
        self.title = title; self.text = text; self.about = about
    }
}

/// The answer: `status` is ok | refused | none, `text` the sentence for the caller, and `landings`
/// the branches the answer is about.
public struct WireLandingReply: Codable, Equatable, Sendable {
    public var status: String
    public var text: String?
    public var landings: [WireLandingRow]

    public init(status: String, text: String? = nil, landings: [WireLandingRow] = []) {
        self.status = status; self.text = text; self.landings = landings
    }
}

/// One intake's branch, and its landing when one is open.
public struct WireLandingRow: Codable, Equatable, Sendable {
    public var intake: UUID
    public var title: String
    public var branch: String
    public var worktree: String
    public var landing: WireLanding?
    public var log: String?

    public init(intake: UUID, title: String, branch: String, worktree: String, landing: WireLanding? = nil, log: String? = nil) {
        self.intake = intake; self.title = title; self.branch = branch; self.worktree = worktree
        self.landing = landing; self.log = log
    }
}
