import Combine
import FleetKit
import Foundation
import HostKit

/// Turns changes to the paired hosts — a link coming up or dropping, a cloud interruption
/// notice — into `host.changed` events on the fleet log, so `flightdeck tail` (and anything
/// else following the fleet) hears "cloudq2 is reclaiming" the moment the hostd pushes it,
/// rather than at its next `host ls` poll.
///
/// One event per host whose `host ls` row changed, never one per raw link state: a row is what
/// a consumer acts on, and `HostProjection.row` is the one place that decides it, so `host ls`
/// and the event cannot disagree.
@MainActor
final class HostEventRelay {
    private var last: [String: WireHost] = [:]
    private var subscription: AnyCancellable?

    /// `record` is the replicator's: the events are fleet-log entries like any store event.
    init(hosts: HostService, record: @escaping ([FleetEvent]) -> Void) {
        last = Dictionary(HostProjection.rows(hosts).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        // Both maps together: `@Published` fires in `willSet`, so a sink on one would read the
        // other through `hosts` and see its old value. CombineLatest hands over both new ones.
        subscription = Publishers.CombineLatest(hosts.$statuses, hosts.$interruptions)
            .dropFirst()
            .sink { [weak self, weak hosts] statuses, interruptions in
                guard let self, let hosts else { return }
                let rows = hosts.registry.hosts.map {
                    HostProjection.row($0, statuses[$0.slot], interruption: interruptions[$0.slot])
                }
                let events = self.changes(to: rows)
                if !events.isEmpty { record(events) }
            }
    }

    /// The rows that differ from the last ones seen, in registry order. A host that went away
    /// (forgotten) sends nothing: there is no row to describe it with, and `host ls` simply
    /// stops listing it.
    func changes(to rows: [WireHost]) -> [FleetEvent] {
        var next: [String: WireHost] = [:]
        var events: [FleetEvent] = []
        for row in rows {
            next[row.name] = row
            if last[row.name] != row { events.append(.hostChanged(row)) }
        }
        last = next
        return events
    }
}
