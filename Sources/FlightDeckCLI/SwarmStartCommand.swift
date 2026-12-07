import FleetKit
import Foundation

// `flightdeck swarm ls|why|start|stop|options` (spec: the desktop's launch sheet, over the wire):
// parsing, the command or request each verb sends, and what it prints. The Mac runs the sheet's own
// launch (`SwarmWireStarter`), so an option left out is the sheet's default and the CLI never names one.
// `swarm pause|resume` are `CLICommand.swarmControl`, run by `IntakeCommandRunner`.

/// A parsed `flightdeck swarm` subcommand. `project` is as typed; the runner resolves it.
public enum SwarmStartCommand: Equatable {
    /// `intake`: run only that released intake's tasks (the sheet's "Run Tasks…"); none runs every
    /// ready task (the project menu's "Run Ready Tasks…"). Named as typed, like `project`: the runner
    /// resolves it (`CLIIntakeResolver`). `cap` nil is auto (`--cap auto`, and the default).
    /// `poolCaps` is POOL → cap.
    case start(project: String, intake: String?, cap: Int?, poolCaps: [String: Int]?, token: UUID?)
    /// `intake`: stop only that intake's swarm; none stops every swarm in the project.
    case stop(project: String, intake: String?)
    case options(project: String, intake: String?)
    /// Every swarm the snapshot carries, or one project's. Reads the snapshot; sends nothing.
    case ls(project: String?)
    /// The one line that says why task `task` is or is not being worked on.
    case why(project: String, task: String)

    public var project: String? {
        switch self {
        case .start(let project, _, _, _, _), .stop(let project, _), .options(let project, _), .why(let project, _):
            return project
        case .ls(let project): return project
        }
    }

    /// What goes on the wire for the resolved project and intake; nil for `ls`, which sends
    /// nothing. `swarm` is the resolved intake's swarm, which `stop` names in place of the intake.
    /// A token is minted here, once per invocation, unless `--token` named one (a retry of the
    /// same start).
    func wire(project id: UUID, intake resolved: UUID?, swarm: UUID? = nil, mint: () -> UUID = UUID.init) -> Wire? {
        switch self {
        case .start(_, _, let cap, let poolCaps, let token):
            return .command(.swarmStart(project: id, token: token ?? mint(), intake: resolved, cap: cap, poolCaps: poolCaps))
        case .stop: return .command(.swarmStop(project: id, swarm: swarm))
        case .options: return .request(.swarmOptions(project: id, intake: resolved))
        case .why(_, let task): return .request(.swarmWhy(project: id, task: task))
        case .ls: return nil
        }
    }

    /// The intake as typed, when the verb names one.
    var intake: String? {
        switch self {
        case .start(_, let intake, _, _, _), .options(_, let intake), .stop(_, let intake): return intake
        case .ls, .why: return nil
        }
    }

    enum Wire: Equatable {
        case command(FleetCommand)
        case request(FleetRequest)
    }
}

extension WireProject {
    /// The intake's live swarm (at most one is, per project and intake) with the id
    /// `swarm.pause/resume/stop` name. Nil from a Mac that sends no `swarms`, or no swarm ids.
    func liveSwarm(of intake: UUID) -> WireSwarm? {
        swarms?.last { $0.intake == intake && $0.state != "stopped" && $0.id != nil }
    }
}

enum SwarmStartArguments {
    static func parse(_ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("swarm: missing subcommand (ls, why, start, stop, options, pause or resume)")
        switch sub {
        case "pause", "resume":
            let project = try c.requirePositional("swarm \(sub): missing project")
            let intake = try intakeFlag(&c, verb: "swarm \(sub)")
            return .swarmControl(project: project, intake: intake, pause: sub == "pause")
        case "ls":
            let project = c.optionalPositional()
            try c.end(verb: "swarm ls")
            return .swarm(.ls(project: project))
        case "why":
            let project = try c.requirePositional("swarm why: missing project")
            let task = try c.requirePositional("swarm why: missing task")
            try c.end(verb: "swarm why")
            return .swarm(.why(project: project, task: task))
        case "start":
            let project = try c.requirePositional("swarm start: missing project")
            var intake: String?, cap: Int?, token: UUID?
            var poolCaps: [String: Int]?
            while let flag = c.nextFlag() {
                switch flag {
                case "--intake": intake = try c.require(after: flag)
                case "--cap": cap = try capValue(&c, flag)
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
            return .swarm(.stop(project: project, intake: try intakeFlag(&c, verb: "swarm stop")))
        case "options":
            let project = try c.requirePositional("swarm options: missing project")
            return .swarm(.options(project: project, intake: try intakeFlag(&c, verb: "swarm options")))
        default:
            throw CLIUsageError("swarm: unknown subcommand \"\(sub)\"")
        }
    }

    /// The verb's only flag, `--intake I`, then the end of its arguments.
    private static func intakeFlag(_ c: inout CLIArguments.Cursor, verb: String) throws -> String? {
        var intake: String?
        while let flag = c.nextFlag() {
            switch flag {
            case "--intake": intake = try c.require(after: flag)
            default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
            }
        }
        try c.end(verb: verb)
        return intake
    }

    /// `N`, or `auto` for the sheet's default (no cap on the wire): the biggest wave of the work.
    private static func capValue(_ c: inout CLIArguments.Cursor, _ flag: String) throws -> Int? {
        let raw = try c.require(after: flag)
        if raw.lowercased() == "auto" { return nil }
        guard let value = Int(raw) else { throw CLIUsageError("\(flag) expects a number or auto, got \"\(raw)\"") }
        return value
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
    /// `swarm ls --json`: one swarm and the project it is in.
    struct Row: Encodable {
        let project: UUID
        let swarm: WireSwarm
    }

    /// `swarm ls`: one line per swarm, `<project>  <intake title | ready tasks>  <state>  <summary>
    /// lane <lane>  <id first 8>`. A swarm with no intake runs every ready task.
    static func list(_ rows: [(WireProject, WireSwarm)]) -> String {
        guard !rows.isEmpty else { return "no swarms" }
        return rows.map { project, swarm in
            let titles = Dictionary((project.intakes ?? []).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            let work = swarm.intake.map { titles[$0] ?? String($0.uuidString.prefix(8)) } ?? "ready tasks"
            let id = swarm.id.map { String($0.uuidString.prefix(8)) } ?? "-"
            return "\(project.name)  \(work)  \(swarm.state)  \(swarm.summary)  lane \(swarm.lane ?? "main")  \(id)"
        }.joined(separator: "\n")
    }

    /// What the launch sheet would offer, in the sheet's own order: caps, the pools and agents,
    /// then the tasks it would list.
    static func options(_ options: WireSwarmOptions) -> String {
        let defaultCap = options.autoCap ? "auto (\(options.defaultCap))" : "\(options.defaultCap)"
        var lines = ["agents at once: default \(defaultCap) (\(options.minCap) to \(options.maxCap))"]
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
