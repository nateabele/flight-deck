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

    /// A circle of waits that the caller would close.
    public struct Circle: Equatable, Sendable {
        /// The entries of the caller, or of its task's last agent, that the chain is waiting for, in any
        /// lane: a lane agent can have locked a file in main.
        public var mine: [LockEntry]
        /// A landing that the chain goes through on the way to them.
        public var landing: LandingHold?
    }

    /// Nil when waiting is safe. Walks from the holders that block the caller through each one's live
    /// wait. A landing in the chain waits for every agent in its way. Expired waits are ignored.
    public func circle(caller: LockHolder, on resources: [String], table: LockTable, now: Date) -> Circle? {
        func waitedFor(by holder: LockHolder, on resources: [String], through landing: LandingHold?) -> [(entry: LockEntry, landing: LandingHold?)] {
            table.blocking(resources, mode: .exclusive, by: holder).map { ($0, landing) }
                + table.landings(blocking: resources, by: holder).flatMap { hold in table.inTheWay(of: hold.run).map { ($0, hold) } }
        }
        var circle = Circle(mine: [], landing: nil)
        var seen: Set<UUID> = []
        var queue = waitedFor(by: caller, on: resources, through: nil)
        while !queue.isEmpty {
            let (e, landing) = queue.removeFirst()
            if e.holder.session == caller.session || (caller.task != nil && e.holder.task == caller.task) {
                if !circle.mine.contains(e) { circle.mine.append(e); circle.landing = circle.landing ?? landing }
                continue
            }
            guard seen.insert(e.holder.session).inserted else { continue }
            for w in live(e.holder.session, now) { queue += waitedFor(by: w.holder, on: w.resources, through: landing) }
        }
        return circle.mine.isEmpty ? nil : circle
    }

    /// The caller's own entries in that circle.
    public func deadlock(caller: LockHolder, on resources: [String], table: LockTable, now: Date) -> [LockEntry]? {
        circle(caller: caller, on: resources, table: table, now: now)?.mine
    }
}
