import Foundation

public enum BeadRef: Hashable, Sendable, Codable {
    case existing(String)
    case new(String)

    public init(parsing raw: String) {
        self = raw.hasPrefix("new:") ? .new(String(raw.dropFirst(4))) : .existing(raw)
    }
    public var wireValue: String {
        switch self { case .existing(let id): id; case .new(let t): "new:\(t)" }
    }
    public init(from decoder: Decoder) throws {
        self.init(parsing: try decoder.singleValueContainer().decode(String.self))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer(); try c.encode(wireValue)
    }
}

public enum EdgeKind: String, Codable, Sendable { case blocks, related, parentChild = "parent-child" }

public struct Precondition: Codable, Equatable, Sendable {
    public var status: String
    public var assignee: String?
    public init(status: String, assignee: String?) { self.status = status; self.assignee = assignee }
}

public enum DeliveryRating: String, Codable, Sendable, CaseIterable { case clarifying, scopeChange, invalidating }

public struct Delivery: Codable, Equatable, Sendable {
    public var rating: DeliveryRating
    public var reason: String
    public init(rating: DeliveryRating, reason: String) { self.rating = rating; self.reason = reason }
}

public struct FieldSet: Codable, Equatable, Sendable {
    public var title: String?
    public var description: String?
    public var acceptance: String?
    public var priority: Int?
    /// Minutes one agent needs from claim to close. nil leaves the task's estimate as it is.
    public var estimateMinutes: Int?
    public init(title: String? = nil, description: String? = nil, acceptance: String? = nil, priority: Int? = nil,
                estimateMinutes: Int? = nil) {
        self.title = title; self.description = description; self.acceptance = acceptance; self.priority = priority
        self.estimateMinutes = estimateMinutes
    }
    public var isEmpty: Bool {
        title == nil && description == nil && acceptance == nil && priority == nil && estimateMinutes == nil
    }
}

/// A new task kind a planning agent proposes when no listed kind fits (spec L3-R §4). Its
/// weights travel as `[{dimension, weight}]`: strict-mode output schemas cannot describe an
/// open-keyed object, so the dictionary exists only on this side of the wire.
public struct KindProposal: Codable, Equatable, Sendable {
    public var name: String
    public var description: String
    public var dimensions: [String: Double]

    public init(name: String, description: String, dimensions: [String: Double]) {
        self.name = name; self.description = description; self.dimensions = dimensions
    }

    private struct Weight: Codable { let dimension: String; let weight: Double }
    private enum Key: String, CodingKey { case name, description, dimensions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        var dims: [String: Double] = [:]
        for w in try c.decodeIfPresent([Weight].self, forKey: .dimensions) ?? [] { dims[w.dimension] = w.weight }
        dimensions = dims
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encode(dimensions.sorted { $0.key < $1.key }.map { Weight(dimension: $0.key, weight: $0.value) }, forKey: .dimensions)
    }
}

public struct NewBead: Codable, Equatable, Sendable {
    public var tempId: String
    public var title: String
    public var type: String
    public var priority: Int
    public var description: String
    public var acceptance: String?
    public var labels: [String]
    /// The kind planning classified this task as — an id in the project's kind registry.
    public var taskKind: KindID?
    /// Planning's new kind, when no listed one fits. Wins over `taskKind` when both are set.
    public var kindProposal: KindProposal?
    /// The visuals this task must match. The agent chooses them (they will be in its schema);
    /// code writes only the "Fidelity references" text from them, so the section's wording and
    /// links are deterministic (V-R3). nil on every change set written before visuals existed.
    public var visualRefs: [VisualRef]?
    /// The architecture-block entries this task implements, by entry key (`ArchOutline`'s keys:
    /// a module's path, `<module>#<symbol>`, a package's path). nil on every change set written
    /// before the architecture view existed, and when the plan has no `fd-arch` block: "cites
    /// nothing". `[]` is an explicit "cites nothing" that a `replace` uses to drop refs.
    public var archRefs: [String]?
    /// Minutes one coding agent needs from claim to close, tests and verification included.
    /// nil on every change set written before estimates existed; a `replace` that leaves it nil
    /// keeps the old one.
    public var estimateMinutes: Int?
    /// Set when this task is a need: something only a person can provide. nil on every change set
    /// written before needs existed, and on every ordinary task.
    public var need: Need?
    public var isNeed: Bool { need != nil }
    public init(tempId: String, title: String, type: String = "task", priority: Int = 2,
                description: String, acceptance: String? = nil, labels: [String] = [],
                taskKind: KindID? = nil, kindProposal: KindProposal? = nil, visualRefs: [VisualRef]? = nil,
                archRefs: [String]? = nil, estimateMinutes: Int? = nil, need: Need? = nil) {
        self.need = need
        self.tempId = tempId; self.title = title; self.type = type; self.priority = priority
        self.description = description; self.acceptance = acceptance; self.labels = labels
        self.taskKind = taskKind; self.kindProposal = kindProposal; self.visualRefs = visualRefs
        self.archRefs = archRefs; self.estimateMinutes = estimateMinutes
    }
}

public enum ChangeOp: Equatable, Sendable {
    case createBead(NewBead)
    case addEdge(from: BeadRef, to: BeadRef, kind: EdgeKind)
    case editBead(id: String, set: FieldSet, pre: Precondition, delivery: Delivery?)
    case reopen(id: String, reason: String, pre: Precondition)
    case followUp(tempId: String, of: String, title: String, description: String, pre: Precondition, estimateMinutes: Int?)

    /// The existing bead this op writes to, if any — what drift and release recheck.
    public var existingTarget: String? {
        switch self {
        case .createBead: nil
        case .addEdge(let from, _, _): if case .existing(let id) = from { id } else { nil }
        case .editBead(let id, _, _, _), .reopen(let id, _, _): id
        case .followUp(_, let of, _, _, _, _): of
        }
    }
}

extension ChangeOp: Codable {
    private enum Key: String, CodingKey {
        case op, tempId, title, type, priority, description, acceptance, labels, taskKind, kindProposal, visualRefs, archRefs, estimateMinutes, need
        case from, to, kind, id, set, pre, delivery, reason, of
    }
    public struct UnknownOp: Error, Equatable { public let op: String }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let op = try c.decode(String.self, forKey: .op)
        switch op {
        // `createBead`/`editBead` are the names that tapes written before the rename carry, and that
        // an agent still remembering them emits; both spellings decode to the same op.
        case "createTask", "createBead":
            self = .createBead(NewBead(
                tempId: try c.decode(String.self, forKey: .tempId),
                title: try c.decode(String.self, forKey: .title),
                type: try c.decodeIfPresent(String.self, forKey: .type) ?? "task",
                priority: try c.decodeIfPresent(Int.self, forKey: .priority) ?? 2,
                description: try c.decode(String.self, forKey: .description),
                acceptance: try c.decodeIfPresent(String.self, forKey: .acceptance),
                labels: try c.decodeIfPresent([String].self, forKey: .labels) ?? [],
                // `""` is no kind: a model that cannot classify sometimes answers an empty string
                // rather than null, and an empty id would route as an unknown kind.
                taskKind: try c.decodeIfPresent(KindID.self, forKey: .taskKind).flatMap { $0.rawValue.isEmpty ? nil : $0 },
                kindProposal: try c.decodeIfPresent(KindProposal.self, forKey: .kindProposal),
                visualRefs: try c.decodeIfPresent([VisualRef].self, forKey: .visualRefs),
                archRefs: try c.decodeIfPresent([String].self, forKey: .archRefs),
                estimateMinutes: try c.decodeIfPresent(Int.self, forKey: .estimateMinutes),
                need: try c.decodeIfPresent(Need.self, forKey: .need)))
        case "addEdge":
            self = .addEdge(from: try c.decode(BeadRef.self, forKey: .from),
                            to: try c.decode(BeadRef.self, forKey: .to),
                            kind: try c.decodeIfPresent(EdgeKind.self, forKey: .kind) ?? .blocks)
        case "editTask", "editBead":
            self = .editBead(id: try c.decode(String.self, forKey: .id),
                             set: try c.decode(FieldSet.self, forKey: .set),
                             pre: try c.decode(Precondition.self, forKey: .pre),
                             delivery: try c.decodeIfPresent(Delivery.self, forKey: .delivery))
        case "reopen":
            self = .reopen(id: try c.decode(String.self, forKey: .id),
                           reason: try c.decode(String.self, forKey: .reason),
                           pre: try c.decode(Precondition.self, forKey: .pre))
        case "followUp":
            self = .followUp(tempId: try c.decode(String.self, forKey: .tempId),
                             of: try c.decode(String.self, forKey: .of),
                             title: try c.decode(String.self, forKey: .title),
                             description: try c.decode(String.self, forKey: .description),
                             pre: try c.decode(Precondition.self, forKey: .pre),
                             estimateMinutes: try c.decodeIfPresent(Int.self, forKey: .estimateMinutes))
        default:
            throw UnknownOp(op: op)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .createBead(let b):
            try c.encode("createTask", forKey: .op)
            try c.encode(b.tempId, forKey: .tempId); try c.encode(b.title, forKey: .title)
            try c.encode(b.type, forKey: .type); try c.encode(b.priority, forKey: .priority)
            try c.encode(b.description, forKey: .description)
            try c.encodeIfPresent(b.acceptance, forKey: .acceptance); try c.encode(b.labels, forKey: .labels)
            try c.encodeIfPresent(b.taskKind, forKey: .taskKind)
            try c.encodeIfPresent(b.kindProposal, forKey: .kindProposal)
            // Absent when nil, so a change set with no visuals keeps the exact bytes it had.
            try c.encodeIfPresent(b.visualRefs, forKey: .visualRefs)
            try c.encodeIfPresent(b.archRefs, forKey: .archRefs)
            try c.encodeIfPresent(b.estimateMinutes, forKey: .estimateMinutes)
            try c.encodeIfPresent(b.need, forKey: .need)
        case .addEdge(let from, let to, let kind):
            try c.encode("addEdge", forKey: .op)
            try c.encode(from, forKey: .from); try c.encode(to, forKey: .to); try c.encode(kind, forKey: .kind)
        case .editBead(let id, let set, let pre, let delivery):
            try c.encode("editTask", forKey: .op)
            try c.encode(id, forKey: .id); try c.encode(set, forKey: .set); try c.encode(pre, forKey: .pre)
            try c.encodeIfPresent(delivery, forKey: .delivery)
        case .reopen(let id, let reason, let pre):
            try c.encode("reopen", forKey: .op)
            try c.encode(id, forKey: .id); try c.encode(reason, forKey: .reason); try c.encode(pre, forKey: .pre)
        case .followUp(let tempId, let of, let title, let description, let pre, let estimateMinutes):
            try c.encode("followUp", forKey: .op)
            try c.encode(tempId, forKey: .tempId); try c.encode(of, forKey: .of)
            try c.encode(title, forKey: .title); try c.encode(description, forKey: .description)
            try c.encode(pre, forKey: .pre)
            try c.encodeIfPresent(estimateMinutes, forKey: .estimateMinutes)
        }
    }
}

public struct ChangeSet: Codable, Equatable, Sendable {
    public var graphObservedAt: Date
    public var ops: [ChangeOp]
    public init(graphObservedAt: Date, ops: [ChangeOp]) { self.graphObservedAt = graphObservedAt; self.ops = ops }

    public static func decode(_ data: Data) throws -> ChangeSet { try IntakeJSON.decoder.decode(ChangeSet.self, from: data) }
    public func encoded() throws -> Data { try IntakeJSON.encoder.encode(self) }
}

public enum IntakeJSON {
    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        // Custom date decoding: accept ISO8601 with or without fractional seconds.
        // Task 5 fixtures emit 2026-09-26T20:00:00Z (no fractions); Intake persists with fractions.
        // Both forms must decode successfully.
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let dateString = try container.decode(String.self)

            // Try ISO8601 formatter with fractional seconds first
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: dateString) {
                return date
            }

            // Fall back to formatter without fractional seconds
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: dateString) {
                return date
            }

            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(dateString)")
        }
        return d
    }()
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        // Encode dates as ISO8601 with fractional seconds (millisecond precision).
        // This ensures round-trip fidelity for intake timestamps.
        e.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            // Not `.iso8601`: that strategy drops fractional seconds, so a date written with
            // it would come back up to a second earlier and `Intake` would stop equalling
            // itself after a save/load (see `Intake.init`'s millisecond rounding).
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let formatted = formatter.string(from: date)
            try container.encode(formatted)
        }
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    /// Renders a date exactly as `encoder` would inside a JSON string field — used to embed
    /// a timestamp (e.g. `graphObservedAt`) into prompt text rather than a JSON payload,
    /// while keeping it byte-for-byte what the encoder would have written.
    public static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
