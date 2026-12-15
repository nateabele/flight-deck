import Foundation

/// Who is waiting for what. A wait counts only until its deadline, so a waiter that stops polling
/// drops out of every check.
public struct LockWaits: Sendable {
    private struct Wait { var holder: LockHolder; var resources: [String]; var until: Date }
    /// Session → lane → its wait there. One request may name files in two checkouts.
    private var waits: [UUID: [String: Wait]] = [:]
    public init() {}

    /// `holder` is the waiter as it asks, in the lane the resources are in. Its locks may be in another.
    public mutating func wait(_ holder: LockHolder, on resources: [String], until: Date) {
        waits[holder.session, default: [:]][holder.lane] = Wait(holder: holder, resources: resources, until: until)
    }

    public mutating func clear(_ session: UUID) { waits[session] = nil }

    public func isWaiting(_ session: UUID, now: Date) -> Bool { !live(session, now).isEmpty }

    /// By lane, so that the caller's locks are always named in one order.
    private func live(_ session: UUID, _ now: Date) -> [Wait] {
        (waits[session] ?? [:]).values.filter { $0.until > now }.sorted { $0.holder.lane < $1.holder.lane }
    }

    /// The caller's own entries that the chain of live waiters is waiting for; nil when waiting is safe.
    /// Walks from the holders that block the caller through each one's live wait. A landing in the chain
    /// waits for every agent in its way. A cycle exists only if the walk reaches an entry of
    /// the caller's, in any lane, or of its task's last agent. Expired waits are ignored.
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
            if e.holder.session == caller.session || LockTable.owns(caller, e) {
                if !mine.contains(e) { mine.append(e) }
                continue
            }
            guard seen.insert(e.holder.session).inserted else { continue }
            for w in live(e.holder.session, now) { queue += waitedFor(by: w.holder, on: w.resources) }
        }
        return mine.isEmpty ? nil : mine
    }
}
