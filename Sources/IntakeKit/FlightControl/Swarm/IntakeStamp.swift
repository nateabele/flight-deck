import Foundation

/// The mark Flight Deck writes into a task's `external_ref` when an intake releases it:
/// `fd:<intake UUID>:<tempId>`. It ties a task to its intake without a side table.
public struct IntakeStamp: Equatable, Sendable {
    public let intake: UUID
    public let tempId: String
    public init(intake: UUID, tempId: String) { self.intake = intake; self.tempId = tempId }

    public var externalRef: String { "fd:\(intake.uuidString):\(tempId)" }

    /// Splits on the first two colons only, so a temp id may hold a colon. The UUID is read
    /// case-insensitively. Any other ref (or nil) is not a stamp.
    public static func parse(_ ref: String?) -> IntakeStamp? {
        guard let ref else { return nil }
        let parts = ref.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "fd", !parts[2].isEmpty,
              let uuid = UUID(uuidString: String(parts[1])) else { return nil }
        return IntakeStamp(intake: uuid, tempId: String(parts[2]))
    }

    /// The (task id, ref) pairs a backfill writes: idMap entries whose task exists, is not
    /// tombstoned and has no `external_ref`. Sorted by task id.
    public static func backfill(intake: UUID, idMap: [String: String],
                                graph: GraphSnapshot) -> [(id: String, ref: String)] {
        idMap.compactMap { tempId, taskId -> (id: String, ref: String)? in
            guard let bead = graph.beads[taskId], bead.status != "tombstone",
                  bead.externalRef == nil else { return nil }
            return (taskId, IntakeStamp(intake: intake, tempId: tempId).externalRef)
        }
        .sorted { $0.id < $1.id }
    }
}

/// A gate is a task that waits on something outside the swarm. Gates are never admitted or traversed.
public enum TaskGate {
    public static let labels: Set<String> = ["need", "external-dependency"]
    public static func isGate(_ bead: BeadSnapshot) -> Bool {
        bead.status == "deferred" || !labels.isDisjoint(with: bead.labels)
    }
}
