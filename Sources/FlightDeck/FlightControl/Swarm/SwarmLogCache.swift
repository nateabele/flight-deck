import Foundation
import IntakeKit

/// The swarm logs as decoded, per swarm, read again only once a log file's size or modification
/// date moves, and the actual task times built from them, per list of swarms, built again only
/// once one of those files moves. The ETA coordinator reads it on every live change, and the task
/// views and the phone read a stopped swarm's actuals from it, so an unchanged log is decoded once.
@MainActor
final class SwarmLogCache {
    /// A log file as `stat` sees it; nil for one not written yet.
    private struct Stamp: Equatable {
        var size: Int
        var modified: Date
    }

    private let store: SwarmStore
    private var decoded: [UUID: (stamp: Stamp?, entries: [SwarmLogEntry])] = [:]
    private var built: [[UUID]: (stamps: [Stamp?], actuals: TaskActuals)] = [:]

    init(store: SwarmStore) { self.store = store }

    /// Each swarm's log, in `ids` order.
    func logs(_ ids: [UUID]) -> [[SwarmLogEntry]] { ids.map { log($0).entries } }

    /// `TaskActuals.build` over the swarms' logs.
    func actuals(_ ids: [UUID]) -> TaskActuals {
        let logs = ids.map(log)
        let stamps = logs.map(\.stamp)
        if let hit = built[ids], hit.stamps == stamps { return hit.actuals }
        let actuals = TaskActuals.build(logs.map(\.entries))
        built[ids] = (stamps, actuals)
        return actuals
    }

    private func log(_ id: UUID) -> (stamp: Stamp?, entries: [SwarmLogEntry]) {
        let stamp = Self.stamp(store.logURL(swarm: id))
        if let hit = decoded[id], hit.stamp == stamp { return hit }
        // Stamped before the read: a line appended in between is read now and again next time.
        let read = (stamp: stamp, entries: stamp == nil ? [] : store.log(swarm: id))
        decoded[id] = read
        return read
    }

    private static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date else { return nil }
        return Stamp(size: size, modified: modified)
    }
}
