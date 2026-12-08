import Foundation

/// Who is waiting for what. A wait counts only until its deadline, so a waiter that stops polling
/// drops out of every check.
public struct LockWaits: Sendable {
    private var waits: [UUID: (resources: [String], until: Date)] = [:]
    public init() {}

    public mutating func wait(_ session: UUID, on resources: [String], until: Date) {
        waits[session] = (resources, until)
    }

    public mutating func clear(_ session: UUID) { waits[session] = nil }

    public func isWaiting(_ session: UUID, now: Date) -> Bool { waits[session].map { $0.until > now } ?? false }

    /// Who is waiting at `now`, and for what.
    public func live(at now: Date) -> [UUID: [String]] {
        waits.filter { $0.value.until > now }.mapValues(\.resources)
    }

    /// The caller's own entries that the chain of live waiters is waiting for; nil when waiting is safe.
    /// Walks from the holders that block the caller through each one's live wait. A cycle exists only
    /// if the walk reaches an entry the caller holds. Expired waits are ignored.
    public func deadlock(caller: UUID, on resources: [String], table: LockTable, now: Date) -> [LockEntry]? {
        func holder(of s: UUID) -> LockHolder {
            table.entries.first { $0.holder.session == s }?.holder
                ?? LockHolder(session: s, agentName: "", task: nil, lane: "main")
        }
        var mine: [LockEntry] = []
        var seen: Set<UUID> = [caller]
        var queue = table.blocking(resources, mode: .exclusive, by: holder(of: caller)).map(\.holder.session)
        while !queue.isEmpty {
            let s = queue.removeFirst()
            guard s != caller, seen.insert(s).inserted else { continue }
            guard let w = waits[s], w.until > now else { continue }
            for e in table.blocking(w.resources, mode: .exclusive, by: holder(of: s)) {
                if e.holder.session == caller {
                    if !mine.contains(e) { mine.append(e) }
                } else {
                    queue.append(e.holder.session)
                }
            }
        }
        return mine.isEmpty ? nil : mine
    }
}
