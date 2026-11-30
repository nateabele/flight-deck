import Foundation

/// What the project ETA simulates: the tasks the swarm runs and the outside tasks they wait on,
/// each with the time it has left, the cap, and the order the scheduler dispatches in.
public struct ETAInput: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case done
        /// In progress: holds a slot from now until `remaining` minutes from now.
        case running(remaining: Double)
        /// Not started: `work` is its estimate plus the per-task overhead.
        case queued(work: Double)
        /// Someone else runs it, so it takes no slot; it finishes `finish` minutes from now. Nil
        /// is open with no estimate: treated as finishing now, and counted.
        case outside(finish: Double?)
    }

    public struct Task: Equatable, Sendable {
        public var id: String
        public var dependsOn: [String]
        public var state: State
        /// It has no estimate of its own; its time is a median of the set's.
        public var isFallback: Bool
        public init(id: String, dependsOn: [String] = [], state: State, isFallback: Bool = false) {
            self.id = id; self.dependsOn = dependsOn; self.state = state; self.isFallback = isFallback
        }
    }

    public var tasks: [Task]
    public var cap: Int
    /// The dispatch order of queued tasks; ids it leaves out follow in `tasks` order.
    public var order: [String]
    public init(tasks: [Task], cap: Int, order: [String] = []) {
        self.tasks = tasks; self.cap = cap; self.order = order
    }
}

extension ETAInput {
    /// Only `ids` and what they wait on (a launch of some of a swarm's tasks). A task outside `ids`
    /// that is not done is somebody else's work: it takes no slot, finishing when it would have
    /// (a running one) or counted as unestimated (a queued one).
    public func restricted(to ids: Set<String>) -> ETAInput {
        let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var keep = Set<String>()
        var stack = ids.filter { byID[$0] != nil }.sorted()
        while let id = stack.popLast() {
            guard keep.insert(id).inserted, let task = byID[id] else { continue }
            stack += task.dependsOn
        }
        let kept = tasks.filter { keep.contains($0.id) }.map { task -> Task in
            var task = task
            task.dependsOn = task.dependsOn.filter(keep.contains)
            if !ids.contains(task.id) {
                switch task.state {
                case .running(let remaining): task.state = .outside(finish: remaining)
                case .queued: task.state = .outside(finish: nil)
                case .done, .outside: break
                }
                task.isFallback = false
            }
            return task
        }
        return ETAInput(tasks: kept, cap: cap, order: order.filter(ids.contains))
    }
}

public struct ETAResult: Equatable, Sendable {
    /// Minutes from now until the last running or queued task finishes.
    public var makespan: Double
    /// The critical path: the longest `dependsOn` chain of time left, as if the cap were unlimited.
    public var floor: Double
    /// Minutes from now each running or queued task starts and finishes.
    public var start: [String: Double]
    public var finish: [String: Double]
    /// TaskSet wave → its last finish − its first start, over the tasks that run.
    public var waveSpans: [Int: Double]
    /// Open outside tasks with no estimate, counted as finishing now.
    public var waitingOutside: Int
    /// Tasks whose time is a median stand-in.
    public var unestimated: Int
    /// The agents at once the simulation ran at, so a line that names it ("at 9 agents") is the
    /// number behind the minutes.
    public var cap: Int
}

extension TaskSet {
    /// The tasks the swarm runs for this plan: the non-dropped ones it creates or follows up (once
    /// `released`, only those the release created). The one rule the project ETA and the wave
    /// progress share.
    public func swarmNodes(released: Bool) -> [Node] {
        nodes.filter { node in
            let isCreate = switch node.origin { case .new, .followUp: true; case .edit, .reopen, .existing: false }
            return isCreate && !node.isDropped && node.need == nil && (!released || node.releasedID != nil)
        }
    }
}

/// The project ETA (spec §6): the swarm simulated as list scheduling, the ready queue filled up
/// to the cap in scheduler order, so it neither waits on a wave's unrelated long task nor runs
/// a wave wider than the cap at once. Pure and deterministic.
public enum ProjectETA {
    /// The agents a snapshot assumes when nothing says otherwise. A plan not yet launched is
    /// simulated at its own auto cap instead (`SwarmAutoCap`), the number a swarm would start with.
    public static let defaultCap = 3

    public static func simulate(_ input: ETAInput, waves: [String: Int] = [:]) -> ETAResult {
        // A NaN or negative time would stall or rewind the clock: every time is cleaned first.
        let tasks = input.tasks.map { task in
            var task = task
            switch task.state {
            case .done: break
            case .running(let remaining): task.state = .running(remaining: minutes(remaining))
            case .queued(let work): task.state = .queued(work: minutes(work))
            case .outside(let finish): task.state = .outside(finish: finish.map(minutes))
            }
            return task
        }
        let cap = max(input.cap, 1)
        let index = Dictionary(tasks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Sorted, so the floor's walk (and its cycle cut) is the same on every run.
        let deps = tasks.map { Set($0.dependsOn.compactMap { index[$0] }).sorted() }

        var finishesAt = [Double](repeating: 0, count: tasks.count)
        var holdsSlot = [Bool](repeating: false, count: tasks.count)
        var pending: [Int] = []   // running or outside, not finished yet
        var start: [String: Double] = [:], finish: [String: Double] = [:]
        var waitingOutside = 0
        for (i, task) in tasks.enumerated() {
            switch task.state {
            case .done, .queued:
                break
            case .running(let remaining):
                finishesAt[i] = remaining
                holdsSlot[i] = true
                pending.append(i)
                start[task.id] = 0
                finish[task.id] = remaining
            case .outside(let at):
                finishesAt[i] = at ?? 0
                pending.append(i)
                if at == nil { waitingOutside += 1 }
            }
        }

        // How many unfinished tasks each one still waits on, and who waits on each.
        var waitingOn = [Int](repeating: 0, count: tasks.count)
        var dependents = [[Int]](repeating: [], count: tasks.count)
        for (i, taskDeps) in deps.enumerated() {
            for dep in taskDeps {
                dependents[dep].append(i)
                if tasks[dep].state != .done { waitingOn[i] += 1 }
            }
        }

        // Queued tasks in dispatch order: `order` first, then the rest as `tasks` lists them.
        let isQueued = tasks.map { if case .queued = $0.state { true } else { false } }
        var seen = Set<Int>()
        var queue = (input.order.compactMap { index[$0] } + tasks.indices).filter { isQueued[$0] && seen.insert($0).inserted }

        var t = 0.0
        var running = holdsSlot.filter { $0 }.count
        func begin(_ i: Int) {
            guard case .queued(let work) = tasks[i].state else { return }
            start[tasks[i].id] = t
            finish[tasks[i].id] = t + work
            finishesAt[i] = t + work
            holdsSlot[i] = true
            pending.append(i)
            running += 1
        }
        while true {
            // Everything that finishes by t is released before any slot fills.
            var stillPending: [Int] = []
            for i in pending {
                guard finishesAt[i] <= t else { stillPending.append(i); continue }
                if holdsSlot[i] { running -= 1 }
                for dependent in dependents[i] { waitingOn[dependent] -= 1 }
            }
            pending = stillPending

            var waiting: [Int] = []
            for i in queue {
                if running < cap, waitingOn[i] == 0 { begin(i) } else { waiting.append(i) }
            }
            queue = waiting
            // A deadlock (a cycle): nothing will ever free these, so the first one goes anyway.
            if pending.isEmpty, !queue.isEmpty { begin(queue.removeFirst()) }
            guard running > 0 || !queue.isEmpty, let next = pending.map({ finishesAt[$0] }).min() else { break }
            t = next
        }

        var spanStart: [Int: Double] = [:], spanEnd: [Int: Double] = [:]
        for task in tasks {
            guard let wave = waves[task.id], let s = start[task.id], let f = finish[task.id] else { continue }
            spanStart[wave] = min(spanStart[wave] ?? s, s)
            spanEnd[wave] = max(spanEnd[wave] ?? f, f)
        }
        let waveSpans = spanEnd.reduce(into: [Int: Double]()) { $0[$1.key] = $1.value - spanStart[$1.key]! }

        return ETAResult(makespan: finish.values.max() ?? 0, floor: longestChain(tasks, deps: deps), start: start, finish: finish,
                         waveSpans: waveSpans, waitingOutside: waitingOutside,
                         unestimated: tasks.filter(\.isFallback).count, cap: cap)
    }

    /// The longest `dependsOn` chain of time left ending at a running or queued task, with no
    /// cap. A running task and an outside one start their chain (one is under way, the other's
    /// finish is a time from now); a done task adds nothing. A cycle's edge back adds nothing.
    private static func longestChain(_ tasks: [ETAInput.Task], deps: [[Int]]) -> Double {
        var memo = [Double?](repeating: nil, count: tasks.count)
        var visiting = [Bool](repeating: false, count: tasks.count)
        func chain(_ i: Int) -> Double {
            if let known = memo[i] { return known }
            guard !visiting[i] else { return 0 }
            visiting[i] = true
            let value: Double = switch tasks[i].state {
            case .done: 0
            case .running(let remaining): remaining
            case .outside(let at): at ?? 0
            case .queued(let work): (deps[i].map(chain).max() ?? 0) + work
            }
            visiting[i] = false
            memo[i] = value
            return value
        }
        return tasks.indices.filter {
            switch tasks[$0].state { case .running, .queued: true; case .done, .outside: false }
        }.map(chain).max() ?? 0
    }

    /// The simulation's input for `set`. Swarm tasks are the non-dropped tasks it creates or
    /// follows up (once `released`, only those the release created); outside tasks are every
    /// other non-dropped task one of them waits on. `ranking` and `elapsed` key a task by
    /// `Node.taskID`. Nil when no swarm task has an estimate. Every estimate a task still has to
    /// run is scaled to agent time by its own basis' scale (`EstimateScaling`; a re-estimated task
    /// is not); the overhead is a measured time and stays as it is. A task with no estimate takes
    /// the set's median, scaled as the set's estimates are: by the agent-time scale only if every
    /// estimate in it is agent time.
    public static func input(set: TaskSet, released: Bool, cap: Int, ranking: [String],
                             overhead: Double, elapsed: (String) -> Double?,
                             scaling: EstimateScaling = .identity) -> ETAInput? {
        func agentMinutes(_ node: TaskSet.Node, _ minutes: Int) -> Double {
            scaling.scaled(Double(minutes), task: node.taskID)
        }
        let swarm = set.swarmNodes(released: released)
        guard let setMedian = lowerMedian(swarm.compactMap(\.estimateMinutes)) else { return nil }
        let fallbackScale = swarm.filter { $0.estimateMinutes != nil }
            .allSatisfy { scaling.unscaled.contains($0.taskID) || scaling.basis(of: $0.taskID) == .agentWallTime }
            ? scaling.agentWallTime : scaling.legacy
        var byKind: [String: [Int]] = [:]
        for node in swarm {
            if let kind = node.taskKind, let minutes = node.estimateMinutes { byKind[kind, default: []].append(minutes) }
        }

        // Everything a swarm task waits on, in one walk (`TaskSet.upstream(of:)` from all of them).
        let swarmIDs = Set(swarm.map(\.id))
        var dependsOn: [String: [String]] = [:]
        var upstream = Set<String>()
        var stack = Array(swarmIDs)
        while let id = stack.popLast() {
            let deps = set.dependsOn(id).map(\.id)
            dependsOn[id] = deps
            stack += deps.filter { upstream.insert($0).inserted }
        }
        let outsideIDs = Set(set.nodes.filter { !swarmIDs.contains($0.id) && !$0.isDropped && $0.need == nil && upstream.contains($0.id) }.map(\.id))
        let present = swarmIDs.union(outsideIDs)

        let tasks = set.nodes.compactMap { node -> ETAInput.Task? in
            let deps = (dependsOn[node.id] ?? []).filter(present.contains)
            if outsideIDs.contains(node.id) {
                let state: ETAInput.State = node.status == .done ? .done : .outside(finish: node.estimateMinutes.map { agentMinutes(node, $0) })
                return ETAInput.Task(id: node.id, dependsOn: deps, state: state)
            }
            guard swarmIDs.contains(node.id) else { return nil }
            if node.status == .done || node.status == .deferred {
                return ETAInput.Task(id: node.id, dependsOn: deps, state: .done)
            }
            let estimate = node.estimateMinutes.map { agentMinutes(node, $0) }
                ?? fallbackScale.scaled(Double(node.taskKind.flatMap { byKind[$0] }.flatMap(lowerMedian) ?? setMedian))
            let state: ETAInput.State = node.status == .inProgress
                ? .running(remaining: max(estimate - minutes(elapsed(node.taskID) ?? 0), 0.1 * estimate, 1))
                : .queued(work: estimate + minutes(overhead))
            return ETAInput.Task(id: node.id, dependsOn: deps, state: state, isFallback: node.estimateMinutes == nil)
        }

        // The ranking first, then priority (a missing one last), then plan order.
        let rank = Dictionary(ranking.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let order = swarm.enumerated()
            .map { (key: (rank[$1.taskID] ?? .max, $1.priority ?? .max, $0), id: $1.id) }
            .sorted { $0.key < $1.key }
            .map(\.id)
        return ETAInput(tasks: tasks, cap: cap, order: order)
    }

    /// The cap the swarm can actually fill: no more than its pools can run together, and never
    /// below one. No pool caps leaves the cap as it is.
    public static func effectiveCap(cap: Int, poolCaps: [String: Int]) -> Int {
        max(1, poolCaps.isEmpty ? cap : min(cap, poolCaps.values.reduce(0, +)))
    }

    /// A time the simulation can trust: finite and not negative; anything else counts as 0.
    private static func minutes(_ value: Double) -> Double { value.isFinite ? max(value, 0) : 0 }

    /// The lower median, for an even count; nil for none.
    private static func lowerMedian(_ values: [Int]) -> Int? {
        values.isEmpty ? nil : values.sorted()[(values.count - 1) / 2]
    }
}
