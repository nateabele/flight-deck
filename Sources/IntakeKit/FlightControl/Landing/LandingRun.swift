import Foundation

/// Where one landing is. `LandingPolicy` is the only thing that moves it.
public enum LandingStage: String, Codable, Sendable, CaseIterable {
    /// The lane claims nothing new and finishes what it has started.
    case draining
    /// Quiet, and waiting for the project's one landing turn.
    case queued
    case merging
    /// The merge stopped on files that only an agent can settle.
    case conflict
    case testing
    /// The same merge again, because one red run can be a flaky test.
    case retesting
    /// Main without the branch, to learn whose failure it is.
    case testingMain
    /// An agent reads the logs to say which task broke what.
    case triage
    case fixing
    case waitingForMain
    case landed
    case halted

    /// Whether the lane must claim nothing new. Not while `fixing`: the lane's own agents have to
    /// claim the fix, so a hold there would wait for itself.
    public var holdsClaims: Bool { self != .fixing && self != .landed }
}

/// One landing: a lane's finished work on its way to main.
public struct LandingRun: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var project: String
    public var intake: UUID
    public var swarm: UUID
    public var title: String
    public var branch: String
    public var worktree: String
    /// nil when the lane lands work that belongs to no wave.
    public var wave: Int?
    public var stage: LandingStage
    /// When it entered `stage`.
    public var since: Date
    public var startedAt: Date
    public var laneTip: String?
    /// The main commit that `merge` is built on.
    public var mainTip: String?
    /// The merge commit to test and land. nil while there is none that could land.
    public var merge: String?
    /// The test runs of the current merge, oldest first. A run of an earlier merge must not be
    /// judged with them, so a merge that needs tests starts with none.
    public var gates: [UUID]
    /// How often main changed this landing's own files since the last `draining`.
    public var attempts: Int
    /// Merges rebuilt since the last test. More than 0 means the branch passed and only main moved.
    public var rebuilds: Int
    public var conflicts: [String]
    public var failures: [String]
    /// The tasks whose closing ends `fixing`.
    public var fixes: [String]
    /// Why it halted, or what is in the way in `waitingForMain`. nil in every other case.
    public var reason: String?

    public init(id: UUID = UUID(), project: String, intake: UUID, swarm: UUID, title: String, branch: String,
                worktree: String, wave: Int? = nil, stage: LandingStage = .draining, since: Date, startedAt: Date,
                laneTip: String? = nil, mainTip: String? = nil, merge: String? = nil, gates: [UUID] = [],
                attempts: Int = 0, rebuilds: Int = 0, conflicts: [String] = [], failures: [String] = [],
                fixes: [String] = [], reason: String? = nil) {
        self.id = id
        self.project = project
        self.intake = intake
        self.swarm = swarm
        self.title = title
        self.branch = branch
        self.worktree = worktree
        self.wave = wave
        self.stage = stage
        self.since = since
        self.startedAt = startedAt
        self.laneTip = laneTip
        self.mainTip = mainTip
        self.merge = merge
        self.gates = gates
        self.attempts = attempts
        self.rebuilds = rebuilds
        self.conflicts = conflicts
        self.failures = failures
        self.fixes = fixes
        self.reason = reason
    }

    /// Only what says which landing this is, and where, is required. A missing detail must not
    /// lose the run, and with it a branch's way to main.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        project = try c.decode(String.self, forKey: .project)
        intake = try c.decode(UUID.self, forKey: .intake)
        swarm = try c.decode(UUID.self, forKey: .swarm)
        branch = try c.decode(String.self, forKey: .branch)
        worktree = try c.decode(String.self, forKey: .worktree)
        stage = try c.decode(LandingStage.self, forKey: .stage)
        since = try c.decode(Date.self, forKey: .since)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt) ?? since
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? branch
        wave = try c.decodeIfPresent(Int.self, forKey: .wave)
        laneTip = try c.decodeIfPresent(String.self, forKey: .laneTip)
        mainTip = try c.decodeIfPresent(String.self, forKey: .mainTip)
        merge = try c.decodeIfPresent(String.self, forKey: .merge)
        gates = try c.decodeIfPresent([UUID].self, forKey: .gates) ?? []
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        rebuilds = try c.decodeIfPresent(Int.self, forKey: .rebuilds) ?? 0
        conflicts = try c.decodeIfPresent([String].self, forKey: .conflicts) ?? []
        failures = try c.decodeIfPresent([String].self, forKey: .failures) ?? []
        fixes = try c.decodeIfPresent([String].self, forKey: .fixes) ?? []
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }

    /// Halted, or waiting for a file no agent holds. Waiting for an agent has no reason and needs
    /// nobody: that agent commits and the landing goes on.
    public var needsYou: Bool { stage == .halted || (stage == .waitingForMain && reason != nil) }
}

/// What a landing asks the Integrator.
public enum LandingAsk: Equatable, Sendable {
    case conflict([String])
    case failed(logs: [URL], main: URL?, failures: [String], undecided: Bool)
}

/// The agent a landing turns to for what code cannot judge.
@MainActor public protocol LandingHelper: AnyObject {
    /// False when the question could not be put to it.
    func ask(_ ask: LandingAsk, run: LandingRun) async -> Bool
    func retire(project: String)
}
