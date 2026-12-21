import Foundation

/// One swarm, as the planner sees it: its state plus what the controller says about each member.
public struct ReconcileSwarm: Equatable, Sendable {
    public var id: UUID
    public var intake: UUID?
    public var state: SwarmState
    public var stopCause: SwarmStopCause?
    public var banner: String?
    public var members: [String]
    public var waitingOn: [String]
    /// Task → agent name, for live working agents.
    public var working: [String: String]
    /// Tasks with a pending claim, an in-flight launch or a starting agent.
    public var starting: Set<String>
    /// Task → the controller's reason it waits (a cap, a full pool).
    public var waiting: [String: String]
    public var unroutable: [String: String]
    /// Why it can start nothing more, when every slot is in use.
    public var full: String?
    /// Why it starts nothing for now (`SwarmHold.reason`).
    public var hold: String?
    /// It has a branch lane that was not removed.
    public var keepsLane: Bool

    public init(id: UUID, intake: UUID?, state: SwarmState, stopCause: SwarmStopCause? = nil,
                banner: String? = nil, members: [String] = [], waitingOn: [String] = [],
                working: [String: String] = [:], starting: Set<String> = [],
                waiting: [String: String] = [:], unroutable: [String: String] = [:], full: String? = nil,
                hold: String? = nil, keepsLane: Bool = false) {
        self.id = id; self.intake = intake; self.state = state; self.stopCause = stopCause
        self.banner = banner; self.members = members; self.waitingOn = waitingOn
        self.working = working; self.starting = starting; self.waiting = waiting
        self.unroutable = unroutable; self.full = full; self.hold = hold; self.keepsLane = keepsLane
    }
}

/// A closed prerequisite whose code is not known to be in a swarm's checkout.
public struct HiddenCode: Equatable, Sendable {
    public var prerequisite: String
    /// Git could not say, so the code may be there already.
    public var unsure: Bool
    public init(prerequisite: String, unsure: Bool = false) { self.prerequisite = prerequisite; self.unsure = unsure }
}

public enum ReconcileAction: Equatable, Sendable {
    case launch(intake: UUID, members: [String])
    case setMembers(swarm: UUID, members: [String], waitingOn: [String])
    case wake(swarm: UUID)
}

/// Why a task is not (yet) being worked on, or what is working on it.
public enum TaskWhy: Equatable, Sendable {
    case running(agent: String)
    /// Its agent holds it and stopped. Only `SwarmReconciler.why` says so: to a plan it is running.
    case stopped(agent: String, isForWork: Bool, said: String)
    case starting
    case closed
    case waitingOnGate(id: String, title: String)
    case waitingOnTask(id: String, title: String)
    /// The prerequisite is closed, and its code is on another branch.
    case waitingForCode(id: String, title: String)
    /// The prerequisite is closed, and git could not say where its code is.
    case codeUnknown(id: String, title: String)
    case heldOutside(assignee: String)
    case noSwarm(String)
    case swarmPaused(byHand: Bool, banner: String?)
    case swarmIdle
    case waiting(String)
    case unroutable(String)
    case unstaffed
    case notAdmitted

    public var line: String {
        switch self {
        case .running(let agent): return "running: \(agent) is on it"
        case .stopped(let agent, let isForWork, let said):
            return (isForWork ? "waiting for other work: " : "waiting on you: ") + "\(agent) says \(said)"
        case .starting: return "starting: an agent is being started for it"
        case .closed: return "closed"
        case .waitingOnGate(let id, let title): return "waiting on gate \(id) (\(title))"
        case .waitingOnTask(let id, let title): return "waiting on \(id) (\(title)) to close"
        case .waitingForCode(_, let title): return "waiting for \(title) to reach this branch"
        case .codeUnknown(_, let title): return "waiting: git could not say whether \(title) has reached this branch"
        case .heldOutside(let assignee): return "claimed by \(assignee), which no swarm runs"
        case .noSwarm(let reason): return "no swarm: \(reason)"
        case .swarmPaused(let byHand, let banner):
            return byHand ? "its swarm is paused" : "its swarm paused itself: \(banner ?? "")"
        case .swarmIdle: return "its swarm is idle and wakes on the next pass"
        case .waiting(let reason): return "waiting: \(reason)"
        case .unroutable(let reason): return "cannot be routed: \(reason)"
        case .unstaffed: return "ready with no agent and no reason; shown as Unstaffed after 5 minutes"
        case .notAdmitted: return "no live intake admits it"
        }
    }

    /// `noSwarm`'s reason for an intake whose newest swarm was stopped by hand.
    public static let stoppedByHand = "stopped by hand"
    /// `noSwarm`'s reason for an intake whose newest swarm Turn Off stopped.
    public static let turnedOff = "Flight Control turned off"

    /// Ready work nobody is doing and nothing explains. A hand stop, Turn Off, a pause, a cap and
    /// code that has not arrived explain it.
    public var countsAsUnstaffed: Bool {
        switch self {
        case .unstaffed, .unroutable, .swarmIdle: return true
        case .noSwarm(let reason): return reason != Self.stoppedByHand && reason != Self.turnedOff
        default: return false
        }
    }
}

public struct ReconcilePlan: Equatable, Sendable {
    public var actions: [ReconcileAction]
    public var why: [String: TaskWhy]
    /// Intake → titles holding it; present only when nothing of the intake can start.
    public var waitingOn: [UUID: [String]]
    public var unstaffed: [UUID: Set<String>]
    public var members: [UUID: Set<String>]
}

public enum ReconcilePlanner {
    /// Status `open`, not a gate, every dependency closed or tombstoned. A dependency missing from
    /// the graph holds nothing. `hidden`: the tasks whose prerequisite's code is not in the checkout.
    public static func isReady(_ id: String, in graph: GraphSnapshot, hidden: [String: HiddenCode] = [:]) -> Bool {
        guard let bead = graph.beads[id], bead.status == "open", !TaskGate.isGate(bead), hidden[id] == nil else { return false }
        return openDependencies(of: id, in: graph).isEmpty
    }

    /// `swarms` must be oldest first (createdAt order): the last stopped swarm of an intake is read as its newest.
    /// `hidden` holds, by swarm id, the tasks that wait for code in that swarm's checkout. For an intake with
    /// no live swarm it is the newest stopped one's id, or the intake's own when it never had a swarm: the
    /// checkout is then the one a launch would take.
    public static func plan(intakes: [ReleasedIntakeRef], graph: GraphSnapshot, swarms: [ReconcileSwarm],
                            refusals: [UUID: String], hidden: [UUID: [String: HiddenCode]] = [:]) -> ReconcilePlan {
        let resolved = SwarmMembership.resolve(intakes, graph: graph)
        let owner = SwarmMembership.owners(intakes, graph: graph)
        let ordered = intakes.sorted { ($0.releasedAt, $0.id.uuidString) < ($1.releasedAt, $1.id.uuidString) }
        let working = swarms.reduce(into: [String: String]()) { $0.merge($1.working) { a, _ in a } }
        let starting = swarms.reduce(into: Set<String>()) { $0.formUnion($1.starting) }

        var actions: [ReconcileAction] = []
        var why: [String: TaskWhy] = [:]
        var waitingOn: [UUID: [String]] = [:]
        var unstaffed: [UUID: Set<String>] = [:]

        for intake in ordered {
            let members = resolved[intake.id] ?? []
            let sortedMembers = members.sorted()
            let live = swarms.first { $0.intake == intake.id && $0.state != .stopped }
            let newestStopped = swarms.last { $0.intake == intake.id && $0.state == .stopped }
            let hidden = hidden[live?.id ?? newestStopped?.id ?? intake.id] ?? [:]
            let anyReady = members.contains { isReady($0, in: graph, hidden: hidden) }
            // A lane gets main's code only while its swarm is live (`LandingService`), so one that waits for
            // nothing but that must be live. In the main checkout the code arrives by itself.
            let keepsLane = live?.keepsLane ?? newestStopped?.keepsLane ?? false
            let hasWork = anyReady || (keepsLane && members.contains { isReady($0, in: graph) })
            let anyActive = members.contains { graph.beads[$0]?.status == "in_progress" || starting.contains($0) }
            let titles = (anyReady || anyActive) ? [] : holdingTitles(members, graph: graph, hidden: hidden)
            if !titles.isEmpty { waitingOn[intake.id] = titles }

            var noSwarmReason: String?
            if let live {
                if live.members.sorted() != sortedMembers || live.waitingOn.sorted() != titles {
                    actions.append(.setMembers(swarm: live.id, members: sortedMembers, waitingOn: titles))
                }
                if live.state == .idle && hasWork { actions.append(.wake(swarm: live.id)) }
            } else if hasWork {
                if newestStopped?.stopCause == .byHand {
                    noSwarmReason = TaskWhy.stoppedByHand
                } else if newestStopped?.stopCause == .turnedOff {
                    // Turn Off stops every swarm before it reopens their claims; a relaunch would
                    // take them back. It stays stopped until the project is turned on again
                    // (`SwarmService.flightControlTurnedOn`).
                    noSwarmReason = TaskWhy.turnedOff
                } else {
                    actions.append(.launch(intake: intake.id, members: sortedMembers))
                    noSwarmReason = refusals[intake.id] ?? "launching"
                }
            }

            var own = Set<String>()
            for id in sortedMembers {
                let why1 = whyFor(id, graph: graph, hidden: hidden, live: live, noSwarmReason: noSwarmReason,
                                  working: working, starting: starting)
                why[id] = why1
                if why1.countsAsUnstaffed, live?.full == nil { own.insert(id) }
            }
            unstaffed[intake.id] = own
        }

        for (id, bead) in graph.beads where why[id] == nil {
            if IntakeDisplayStatus.isClosed(bead.status) {
                if owner[id] != nil { why[id] = .closed }
            } else {
                why[id] = .notAdmitted
            }
        }
        return ReconcilePlan(actions: actions, why: why, waitingOn: waitingOn, unstaffed: unstaffed,
                             members: resolved)
    }

    private static func openDependencies(of id: String, in graph: GraphSnapshot) -> [String] {
        graph.edges.filter { $0.dependent == id }.map(\.dependency).filter { dep in
            guard let bead = graph.beads[dep] else { return false }
            return !IntakeDisplayStatus.isClosed(bead.status)
        }.sorted()
    }

    private static func holdingTitles(_ members: Set<String>, graph: GraphSnapshot, hidden: [String: HiddenCode]) -> [String] {
        var titles = Set<String>()
        for id in members where graph.beads[id]?.status == "open" {
            let holding = openDependencies(of: id, in: graph) + (hidden[id].map { [$0.prerequisite] } ?? [])
            for dep in holding { titles.insert(graph.beads[dep]?.title ?? dep) }
        }
        return titles.sorted()
    }

    private static func whyFor(_ id: String, graph: GraphSnapshot, hidden: [String: HiddenCode], live: ReconcileSwarm?,
                               noSwarmReason: String?, working: [String: String],
                               starting: Set<String>) -> TaskWhy {
        guard let bead = graph.beads[id] else { return .notAdmitted }
        if IntakeDisplayStatus.isClosed(bead.status) { return .closed }
        if let agent = working[id] { return .running(agent: agent) }
        if starting.contains(id) { return .starting }
        if bead.status == "open" {
            let deps = openDependencies(of: id, in: graph)
            if let gate = deps.first(where: { graph.beads[$0].map(TaskGate.isGate) ?? false }) {
                return .waitingOnGate(id: gate, title: graph.beads[gate]?.title ?? gate)
            }
            if let dep = deps.first { return .waitingOnTask(id: dep, title: graph.beads[dep]?.title ?? dep) }
            if let code = hidden[id] {
                let title = graph.beads[code.prerequisite]?.title ?? code.prerequisite
                return code.unsure ? .codeUnknown(id: code.prerequisite, title: title)
                    : .waitingForCode(id: code.prerequisite, title: title)
            }
        }
        if bead.status == "in_progress" { return .heldOutside(assignee: bead.assignee ?? "someone") }
        let ready = isReady(id, in: graph)
        if let noSwarmReason, ready { return .noSwarm(noSwarmReason) }
        if let live {
            if live.state == .paused {
                let byHand = live.banner == nil
                return .swarmPaused(byHand: byHand, banner: live.banner)
            }
            if let reason = live.hold, ready { return .waiting(reason) }
            if live.state == .idle && ready { return .swarmIdle }
            if let reason = live.waiting[id] { return .waiting(reason) }
            if let reason = live.unroutable[id] { return .unroutable(reason) }
            if let reason = live.full, ready { return .waiting(reason) }
        }
        return ready ? .unstaffed : .waiting("status is \(bead.status)")
    }
}
