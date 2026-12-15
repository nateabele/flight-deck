import Foundation

/// One project's swarm as a client sees it (L3-S §8). This is the only place an account's
/// display name travels on the fleet wire — never its id, never its home, which is what keeps
/// `FleetAccountEmissionTests` true for everything else.
public struct WireSwarm: Codable, Equatable, Sendable {
    public var state: String
    public var summary: String
    public var banner: String?
    public var agents: [WireSwarmAgent]
    public var meters: [WireSwarmMeter]
    public var waiting: Int
    /// An intake swarm's project ETA (the Mac's `ETASnapshot`); all nil for any other swarm and from
    /// a Mac that predates task ETAs. Minutes left, rounded: the phone words them (`~` and steps).
    public var etaMinutes: Int?
    /// When the swarm lands, from the moment the snapshot was built; nil while paused.
    public var etaAt: Date?
    /// The planned wave the swarm is in and how many there are, as a person counts them (1-based).
    public var currentWave: Int?
    public var waveCount: Int?
    /// The wave after which the last re-estimate was applied (1-based, as `currentWave`).
    public var reestimatedAfterWave: Int?
    public var reestimating: Bool?
    /// Open tasks outside the swarm with no estimate, counted as finishing now.
    public var waitingOutside: Int?
    /// The swarm's own id, the one `swarm.pause/resume/stop` name. Nil from a Mac that keys swarms
    /// by project, and on the summed `project.swarm` view a Mac builds for an older phone.
    public var id: UUID?
    /// The intake the swarm runs; nil for a swarm with no intake.
    public var intake: UUID?
    /// Where its agents work: "main", or the branch name.
    public var lane: String?
    /// Its branch on the way to main; nil while nothing lands, and from a Mac that predates landings.
    public var landing: WireLanding?
    public init(state: String, summary: String, banner: String?, agents: [WireSwarmAgent], meters: [WireSwarmMeter], waiting: Int,
                etaMinutes: Int? = nil, etaAt: Date? = nil, currentWave: Int? = nil, waveCount: Int? = nil,
                reestimatedAfterWave: Int? = nil, reestimating: Bool? = nil, waitingOutside: Int? = nil,
                id: UUID? = nil, intake: UUID? = nil, lane: String? = nil, landing: WireLanding? = nil) {
        self.state = state; self.summary = summary; self.banner = banner; self.agents = agents
        self.meters = meters; self.waiting = waiting
        self.etaMinutes = etaMinutes; self.etaAt = etaAt; self.currentWave = currentWave; self.waveCount = waveCount
        self.reestimatedAfterWave = reestimatedAfterWave; self.reestimating = reestimating
        self.waitingOutside = waitingOutside
        self.id = id; self.intake = intake; self.lane = lane; self.landing = landing
    }
}

public struct WireSwarmAgent: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var session: UUID
    public var task: String?
    public var kind: String
    public var model: String
    public var accountName: String?
    public var state: String
    public var marker: String?
    public var contested: Bool
    public var handoffPending: Bool
    public var id: UUID { session }
    public init(session: UUID, task: String?, kind: String, model: String, accountName: String?, state: String,
                marker: String?, contested: Bool, handoffPending: Bool) {
        self.session = session; self.task = task; self.kind = kind; self.model = model; self.accountName = accountName
        self.state = state; self.marker = marker; self.contested = contested; self.handoffPending = handoffPending
    }
}

public struct WireSwarmMeter: Codable, Equatable, Hashable, Sendable {
    public var pool: String
    public var accountName: String
    public var utilization: Double?
    public var state: String
    public init(pool: String, accountName: String, utilization: Double?, state: String) {
        self.pool = pool; self.accountName = accountName; self.utilization = utilization; self.state = state
    }
}
