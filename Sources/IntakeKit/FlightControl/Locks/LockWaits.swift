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

    /// The caller's own entries that the chain of live waiters is waiting for; nil when waiting is safe.
    /// Walks from the holders that block the caller through each one's live wait. A landing in the chain
    /// waits for every agent in its way. A cycle exists only if the walk reaches an entry the caller
    /// holds. Expired waits are ignored.
    public func deadlock(caller: LockHolder, on resources: [String], table: LockTable, now: Date) -> [LockEntry]? {
        func waitedFor(by holder: LockHolder, on resources: [String]) -> [LockEntry] {
            table.blocking(resources, mode: .exclusive, by: holder)
                + table.landings(blocking: resources, by: holder).flatMap { table.inTheWay(of: $0.run) }
        }
        var mine: [LockEntry] = []
        var seen: Set<UUID> = []
        var queue = waitedFor(by: caller, on: resources)
        while !queue.isEmpty {
            let e = queue.removeFirst()
            if e.holder.session == caller.session {
                if !mine.contains(e) { mine.append(e) }
                continue
            }
            guard seen.insert(e.holder.session).inserted else { continue }
            guard let w = waits[e.holder.session], w.until > now else { continue }
            queue += waitedFor(by: e.holder, on: w.resources)
        }
        return mine.isEmpty ? nil : mine
    }
}
