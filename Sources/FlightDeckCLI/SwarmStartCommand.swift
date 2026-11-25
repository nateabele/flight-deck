import FleetKit
import Foundation

// `flightdeck swarm start|stop|options` (spec: the desktop's launch sheet, over the wire): parsing,
// the command or request each verb sends, and what it prints. The Mac runs the sheet's own launch
// (`SwarmWireStarter`), so an option left out is the sheet's default and the CLI never names one.

/// A parsed `flightdeck swarm` subcommand. `project` is as typed; the runner resolves it.
public enum SwarmStartCommand: Equatable {
    /// `intake`: run only that released intake's tasks (the sheet's "Run Tasks…"); none runs every
    /// ready task (the project menu's "Run Ready Tasks…"). Named as typed, like `project`: the runner
    /// resolves it (`CLIIntakeResolver`). `poolCaps` is POOL → cap.
    case start(project: String, intake: String?, cap: Int?, poolCaps: [String: Int]?, token: UUID?)
    case stop(project: String)
    case options(project: String, intake: String?)

    public var project: String {
        switch self {
        case .start(let project, _, _, _, _), .stop(let project), .options(let project, _): return project
        }
    }

    /// What goes on the wire for the resolved project and intake. A token is minted here, once per
    /// invocation, unless `--token` named one (a retry of the same start).
    func wire(project id: UUID, intake resolved: UUID?, mint: () -> UUID = UUID.init) -> Wire {
        switch self {
        case .start(_, _, let cap, let poolCaps, let token):
            return .command(.swarmStart(project: id, token: token ?? mint(), intake: resolved, cap: cap, poolCaps: poolCaps))
        case .stop: return .command(.swarmStop(project: id))
        case .options: return .request(.swarmOptions(project: id, intake: resolved))
        }
    }

    /// The intake as typed, when the verb names one.
    var intake: String? {
        switch self {
        case .start(_, let intake, _, _, _), .options(_, let intake): return intake
        case .stop: return nil
        }
    }

    enum Wire: Equatable {
        case command(FleetCommand)
        case request(FleetRequest)
    }

    /// One sentence for a refusal code of `swarm.start`, `swarm.stop` or `swarm.options`; nil for a code
    /// that is not theirs, which is then printed bare.
    static func sentence(for code: String) -> String? {
        switch code {
        case "unknown_project": return "That project is not open in Flight Deck."
        case "no_flight_control": return "Flight Control is off for that project."
        case "unknown_intake": return "No intake with that id belongs to that project."
        case "not_released": return "That intake has not been released, so it has no tasks to run."
        case "bad_option": return "A cap must be a number from 1 to 16, and a pool cap must name a pool listed by swarm options."
        case "already_running": return "That project already has a swarm that is not stopped. Stop it first, or resume it."
        case "not_ready": return "Flight Control routing is not connected yet. Try again in a moment."
        case "tasks_unreadable": return "Flight Deck could not read the project's tasks."
        case "no_tasks": return "None of the tasks can run: they are unroutable or none is ready."
        case "launch_failed": return "Flight Control could not start the swarm."
        case "no_swarm": return "That project has no swarm."
        case "out_of_scope": return "This session is not allowed to start or stop swarms."
        default: return nil
        }
    }
}

enum SwarmStartArguments {
    static func parse(_ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("swarm: missing subcommand (start, stop, options, pause or resume)")
        switch sub {
        case "pause", "resume":
            let project = try c.requirePositional("swarm \(sub): missing project")
            try c.end(verb: "swarm \(sub)")
            return .swarmControl(project: project, pause: sub == "pause")
        case "start":
            let project = try c.requirePositional("swarm start: missing project")
            var intake: String?, cap: Int?, token: UUID?
            var poolCaps: [String: Int]?
            while let flag = c.nextFlag() {
                switch flag {
                case "--intake": intake = try c.require(after: flag)
                case "--cap": cap = try c.int(after: flag)
                case "--pool-cap":
                    let (pool, value) = try poolCap(try c.require(after: flag))
                    poolCaps = (poolCaps ?? [:]).merging([pool: value]) { _, new in new }
                case "--token": token = try uuid(&c, flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: "swarm start")
                }
            }
            try c.end(verb: "swarm start")
            return .swarm(.start(project: project, intake: intake, cap: cap, poolCaps: poolCaps, token: token))
        case "stop":
            let project = try c.requirePositional("swarm stop: missing project")
            try c.end(verb: "swarm stop")
            return .swarm(.stop(project: project))
        case "options":
            let project = try c.requirePositional("swarm options: missing project")
            var intake: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--intake": intake = try c.require(after: flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: "swarm options")
                }
            }
            try c.end(verb: "swarm options")
            return .swarm(.options(project: project, intake: intake))
        default:
            throw CLIUsageError("swarm: unknown subcommand \"\(sub)\"")
        }
    }

    private static func uuid(_ c: inout CLIArguments.Cursor, _ flag: String) throws -> UUID {
        let raw = try c.require(after: flag)
        guard let id = UUID(uuidString: raw) else { throw CLIUsageError("\(flag) expects a full id, got \"\(raw)\"") }
        return id
    }

    /// `POOL=N`: the pool's id as `swarm options` lists it, and its cap.
    private static func poolCap(_ raw: String) throws -> (String, Int) {
        let parts = raw.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, let value = Int(parts[1]) else {
            throw CLIUsageError("--pool-cap expects POOL=NUMBER, got \"\(raw)\"")
        }
        return (parts[0], value)
    }
}

enum SwarmStartOutput {
    /// What the launch sheet would offer, in the sheet's own order: caps, the pools and agents,
    /// then the tasks it would list.
    static func options(_ options: WireSwarmOptions) -> String {
        var lines = ["agents at once: default \(options.defaultCap) (\(options.minCap) to \(options.maxCap))"]
        if let existing = options.existing { lines.append("existing swarm: \(existing) (start refuses until it is stopped)") }
        if let error = options.error { lines.append("tasks: \(error)") }
        if !options.pools.isEmpty {
            lines.append("pools (--pool-cap POOL=N):")
            for pool in options.pools {
                let cap = options.poolCaps[pool.id].map { "default cap \($0)" } ?? "no default cap"
                lines.append("  \(pool.id)  \(pool.label)  [\(pool.agent)]  \(cap)")
            }
        }
        if !options.agents.isEmpty {
            lines.append("agents:")
            for agent in options.agents {
                let models = agent.models.isEmpty ? "no models listed" : agent.models.joined(separator: ", ")
                lines.append("  \(agent.agent): \(models)" + (agent.defaultModel.map { " (default \($0))" } ?? ""))
            }
        }
        if options.error == nil {
            let runnable = options.tasks.filter { $0.unroutable == nil }.count
            lines.append("tasks: \(runnable) of \(options.tasks.count) can run")
            for task in options.tasks {
                lines.append("  \(task.id)  \(task.title)  " + (task.unroutable.map { "unroutable: \($0)" } ?? task.routing ?? "—"))
            }
        }
        return lines.joined(separator: "\n")
    }
}
