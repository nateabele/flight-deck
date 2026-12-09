import Foundation

// `swarm.options`, `swarm.start` and `swarm.stop`: the local control socket's way to start and
// stop a project's swarm exactly as the desktop's launch sheet does (`flightdeck swarm …`).
//
//     op              request / command                          reply
//     swarm.options   {project, intake?}                         swarmOptions {swarmOptions:{WireSwarmOptions}}
//     swarm.start     {project, token, intake?, cap?, poolCaps?} ack, or err
//                     (no `cap` is auto: the biggest wave of the work the swarm runs)
//     swarm.stop      {project, swarm?}                          ack, or err
//     swarm.why       {project, task}                            swarmWhy {swarmWhy:{WireSwarmWhy}}
//
// Refusal codes of `swarm.start`: `unknown_project`, `no_flight_control`, `unknown_intake`,
// `not_released` (the intake has no tasks yet), `bad_option` (a cap outside `minCap...maxCap`, or
// a pool the Mac does not list), `already_running` (the project's swarm is not stopped),
// `not_ready` (routing is not connected yet), `tasks_unreadable`, `no_tasks` (none of the tasks
// routes) and `launch_failed`. `swarm.stop`: `unknown_project`, `no_swarm`. `swarm.why`:
// `unknown_project`, `no_flight_control`. `swarm.why` is a newer op: a Mac from before it drops
// the socket on it, which the CLI reports as it does any lost connection.
//
// The launch sheet has no model option: a model is part of one task's routing (its Override), so
// it is not an option here either — `agents` lists the models each agent offers for reading only.

/// One enabled agent and the models its adapter offers.
public struct WireLaunchAgent: Codable, Equatable, Sendable {
    public var agent: String
    public var models: [String]
    public var defaultModel: String?

    public init(agent: String, models: [String], defaultModel: String?) {
        self.agent = agent; self.models = models; self.defaultModel = defaultModel
    }
}

/// One pool a task may route to, as Settings names it.
public struct WireLaunchPool: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var agent: String

    public init(id: String, label: String, agent: String) {
        self.id = id; self.label = label; self.agent = agent
    }
}

/// One task the sheet would list, with the routing it shows.
public struct WireLaunchTask: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    /// "claude · opus · pool" — the sheet's own summary line; nil when the task cannot route.
    public var routing: String?
    /// Why the task cannot run, as the sheet greys it; nil for a routable one.
    public var unroutable: String?

    public init(id: String, title: String, routing: String?, unroutable: String?) {
        self.id = id; self.title = title; self.routing = routing; self.unroutable = unroutable
    }
}

/// What the launch sheet offers for one project, and what `swarm.start` fills in for an option
/// left out. `poolCaps` is the sheet's own starting value per pool (a local pool defaults to its
/// slot count; any other has none and is bounded only by `cap`).
public struct WireSwarmOptions: Codable, Equatable, Sendable {
    /// The agents at once the sheet opens with. With `autoCap`, the number auto resolves to for
    /// this project now, so a reader that knows nothing of auto still shows a real number.
    public var defaultCap: Int
    public var minCap: Int
    public var maxCap: Int
    public var poolCaps: [String: Int]
    public var agents: [WireLaunchAgent]
    public var pools: [WireLaunchPool]
    public var tasks: [WireLaunchTask]
    /// The state of the project's swarm when it is not stopped ("running", "paused", "draining"),
    /// which makes `swarm.start` refuse `already_running`.
    public var existing: String?
    /// Why the tasks could not be read; `tasks` is empty then.
    public var error: String?
    /// The sheet opens in auto: `defaultCap` is what auto resolves to, and a `swarm.start` with no
    /// `cap` starts an auto swarm (its cap rises when a later release widens it). False from a Mac
    /// that predates auto, whose `defaultCap` is a fixed number.
    public var autoCap: Bool

    public init(defaultCap: Int, minCap: Int, maxCap: Int, poolCaps: [String: Int], agents: [WireLaunchAgent],
                pools: [WireLaunchPool], tasks: [WireLaunchTask], existing: String? = nil, error: String? = nil,
                autoCap: Bool = false) {
        self.defaultCap = defaultCap; self.minCap = minCap; self.maxCap = maxCap; self.poolCaps = poolCaps
        self.agents = agents; self.pools = pools; self.tasks = tasks; self.existing = existing; self.error = error
        self.autoCap = autoCap
    }

    private enum CodingKeys: String, CodingKey {
        case defaultCap, minCap, maxCap, poolCaps, agents, pools, tasks, existing, error, autoCap
    }

    /// Hand-written so a reply from a Mac that predates `autoCap` still decodes.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        defaultCap = try c.decode(Int.self, forKey: .defaultCap)
        minCap = try c.decode(Int.self, forKey: .minCap)
        maxCap = try c.decode(Int.self, forKey: .maxCap)
        poolCaps = try c.decode([String: Int].self, forKey: .poolCaps)
        agents = try c.decode([WireLaunchAgent].self, forKey: .agents)
        pools = try c.decode([WireLaunchPool].self, forKey: .pools)
        tasks = try c.decode([WireLaunchTask].self, forKey: .tasks)
        existing = try c.decodeIfPresent(String.self, forKey: .existing)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        autoCap = try c.decodeIfPresent(Bool.self, forKey: .autoCap) ?? false
    }
}

/// Why one task is or is not being worked on (`flightdeck swarm why`): the Flight Control
/// reconciler's one line, and the intake that owns the task and that intake's live swarm, each
/// nil when there is none.
public struct WireSwarmWhy: Codable, Equatable, Sendable {
    public var task: String
    public var reason: String
    public var intake: UUID?
    public var swarm: UUID?

    public init(task: String, reason: String, intake: UUID?, swarm: UUID?) {
        self.task = task; self.reason = reason; self.intake = intake; self.swarm = swarm
    }
}
