import Foundation

public struct BeadSnapshot: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var status: String
    public var assignee: String?
    public var updatedAt: String?
    public var labels: [String]
    public var estimatedMinutes: Int?
    public var closeReason: String?
    /// The bead's description, read from `br list`. Never encoded: `graph.json` is handed to an
    /// agent, who has no use for every description.
    public var description: String?
    /// The task's br `external_ref`, read from `br list`. Never encoded, like `description`.
    public var externalRef: String?
    /// The ids this task depends on in the live graph (`blocks` edges, including ones added after
    /// release). Stamped by `ReleasedTaskWatcher` on the snapshots it publishes; never encoded.
    public var blockedBy: [String] = []
    private enum CodingKeys: String, CodingKey {
        case id, title, status, assignee, updatedAt, labels, estimatedMinutes, closeReason
    }
    public init(id: String, title: String, status: String, assignee: String? = nil,
                updatedAt: String? = nil, labels: [String] = [],
                estimatedMinutes: Int? = nil, closeReason: String? = nil, description: String? = nil,
                externalRef: String? = nil) {
        self.description = description
        self.externalRef = externalRef
        self.id = id; self.title = title; self.status = status
        self.assignee = assignee; self.updatedAt = updatedAt; self.labels = labels
        self.estimatedMinutes = estimatedMinutes; self.closeReason = closeReason
    }
    public var precondition: Precondition { Precondition(status: status, assignee: assignee) }
}

/// `dependent` depends on (is blocked by) `dependency` — `br dep add <dependent> <dependency>`,
/// and the `[dependent, dependency]` pairs of `br graph --json`.
public struct DepEdge: Hashable, Codable, Sendable {
    public var dependent: String
    public var dependency: String
    public init(dependent: String, dependency: String) { self.dependent = dependent; self.dependency = dependency }
}

/// Codable so triage can hand it to the agent as `graph.json` (Task 16).
public struct GraphSnapshot: Codable, Equatable, Sendable {
    public var beads: [String: BeadSnapshot]
    public var edges: Set<DepEdge>
    public init(beads: [String: BeadSnapshot] = [:], edges: Set<DepEdge> = []) { self.beads = beads; self.edges = edges }

    /// The file an agent reads calls its entries `tasks`. A snapshot written before that
    /// (`beads`) still decodes, so a saved triage or round directory keeps resuming.
    private enum Key: String, CodingKey { case tasks, beads, edges }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        beads = try c.decodeIfPresent([String: BeadSnapshot].self, forKey: .tasks)
            ?? c.decode([String: BeadSnapshot].self, forKey: .beads)
        edges = try c.decode(Set<DepEdge>.self, forKey: .edges)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(beads, forKey: .tasks)
        try c.encode(edges, forKey: .edges)
    }

    private struct ListEnvelope: Decodable {
        struct Issue: Decodable {
            let id: String; let title: String; let status: String
            let assignee: String?; let updated_at: String?; let labels: [String]?
            let estimated_minutes: Int?; let close_reason: String?; let description: String?; let external_ref: String?
        }
        let issues: [Issue]
    }
    private struct GraphEnvelope: Decodable {
        struct Component: Decodable { let edges: [[String]] }
        let components: [Component]
    }

    /// `br graph --all --json`'s `[dependent, dependency]` pairs, on their own — Observe's
    /// dependency lane needs the edges without the full bead list.
    public static func decodeEdges(graph: Data) throws -> Set<DepEdge> {
        let comps = try JSONDecoder().decode(GraphEnvelope.self, from: graph).components
        return Set(comps.flatMap(\.edges).compactMap { pair -> DepEdge? in
            pair.count == 2 ? DepEdge(dependent: pair[0], dependency: pair[1]) : nil
        })
    }

    /// `list` is `br list --all --json` (closed included); `graph` is `br graph --all --json`.
    public static func decode(list: Data, graph: Data) throws -> GraphSnapshot {
        let issues = try JSONDecoder().decode(ListEnvelope.self, from: list).issues
        let edges = try decodeEdges(graph: graph)
        var beads: [String: BeadSnapshot] = [:]
        for i in issues {
            beads[i.id] = BeadSnapshot(id: i.id, title: i.title, status: i.status,
                                       assignee: i.assignee, updatedAt: i.updated_at, labels: i.labels ?? [],
                                       estimatedMinutes: i.estimated_minutes, closeReason: i.close_reason,
                                       description: i.description, externalRef: i.external_ref)
        }
        return GraphSnapshot(beads: beads, edges: edges)
    }
}
