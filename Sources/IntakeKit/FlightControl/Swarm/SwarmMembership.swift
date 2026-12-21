import Foundation

/// A released intake, as membership sees it.
public struct ReleasedIntakeRef: Equatable, Sendable {
    public var id: UUID
    public var project: String
    public var releasedAt: Date
    public var idMap: [String: String]
    public init(id: UUID, project: String, releasedAt: Date, idMap: [String: String]) {
        self.id = id; self.project = project; self.releasedAt = releasedAt; self.idMap = idMap
    }
}

/// Which tasks each released intake's swarm works on, worked out from the live task graph.
public enum SwarmMembership {
    /// Task → owning intake, for every task stamped by (or in the idMap of) one of `intakes`.
    /// The stamp wins: a stamped task is owned by its stamping intake, or by nobody when that
    /// intake is not in `intakes`. Only a task with no stamp falls back to the idMap.
    public static func owners(_ intakes: [ReleasedIntakeRef], graph: GraphSnapshot) -> [String: UUID] {
        let live = Set(intakes.map(\.id))
        var out: [String: UUID] = [:]
        for (id, bead) in graph.beads {
            if let stamp = IntakeStamp.parse(bead.externalRef), live.contains(stamp.intake) {
                out[id] = stamp.intake
            }
        }
        for intake in sorted(intakes) {
            for taskId in intake.idMap.values where out[taskId] == nil {
                if let bead = graph.beads[taskId], IntakeStamp.parse(bead.externalRef) != nil { continue }
                out[taskId] = intake.id
            }
        }
        return out
    }

    /// Task → the intake whose work it is, also of one that is archived, in the Trash or not listed: the stamp
    /// alone says it. For questions about a branch, whose tasks stay its own whatever became of the intake.
    public static func everyOwner(_ intakes: [ReleasedIntakeRef], graph: GraphSnapshot) -> [String: UUID] {
        var out = owners(intakes, graph: graph)
        for (id, bead) in graph.beads where out[id] == nil { out[id] = IntakeStamp.parse(bead.externalRef)?.intake }
        return out
    }

    /// Intake → its admitted open non-gate task ids: its own, plus open non-gate transitive
    /// prerequisites that no other live intake owns. A shared prerequisite goes to the intake
    /// released first.
    public static func resolve(_ intakes: [ReleasedIntakeRef], graph: GraphSnapshot) -> [UUID: Set<String>] {
        let owner = owners(intakes, graph: graph)
        var dependencies: [String: [String]] = [:]
        for edge in graph.edges { dependencies[edge.dependent, default: []].append(edge.dependency) }
        var admitted = Set<String>()
        var out: [UUID: Set<String>] = [:]
        for intake in sorted(intakes) {
            var members = Set<String>()
            var queue: [String] = []
            for (taskId, ownerId) in owner where ownerId == intake.id {
                guard let bead = graph.beads[taskId], !IntakeDisplayStatus.isClosed(bead.status),
                      !TaskGate.isGate(bead) else { continue }
                members.insert(taskId); admitted.insert(taskId); queue.append(taskId)
            }
            while let current = queue.popLast() {
                for dep in dependencies[current] ?? [] {
                    guard !members.contains(dep), !admitted.contains(dep), owner[dep] == nil,
                          let bead = graph.beads[dep], !IntakeDisplayStatus.isClosed(bead.status),
                          !TaskGate.isGate(bead) else { continue }
                    members.insert(dep); admitted.insert(dep); queue.append(dep)
                }
            }
            out[intake.id] = members
        }
        return out
    }

    private static func sorted(_ intakes: [ReleasedIntakeRef]) -> [ReleasedIntakeRef] {
        intakes.sorted { ($0.releasedAt, $0.id.uuidString) < ($1.releasedAt, $1.id.uuidString) }
    }
}
