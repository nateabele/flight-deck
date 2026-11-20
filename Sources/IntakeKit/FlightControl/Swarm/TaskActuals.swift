import Foundation

/// Real task durations, rebuilt from the swarm logs (spec §7.3). An attempt runs from a claim
/// to the close, reopen, stuck or error that ends it; a handoff does not split it.
public struct TaskActuals: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var closedMinutes: Double     // sum of finished attempts
        public var runningSince: Date?       // open attempt's claim time
        public var firstClaim: Date?
        public var isClosed: Bool            // last attempt ended in .close

        public init(closedMinutes: Double, runningSince: Date? = nil, firstClaim: Date? = nil, isClosed: Bool = false) {
            self.closedMinutes = closedMinutes; self.runningSince = runningSince
            self.firstClaim = firstClaim; self.isClosed = isClosed
        }
    }

    public var byTask: [String: Entry]       // bead id
    public var overheadMinutes: Double?      // median claim→prompt over (task, session) pairs

    public init(byTask: [String: Entry] = [:], overheadMinutes: Double? = nil) {
        self.byTask = byTask; self.overheadMinutes = overheadMinutes
    }

    public static func build(_ logs: [[SwarmLogEntry]]) -> TaskActuals {
        // `sorted` is not guaranteed stable, so ties are broken by input position.
        let merged = logs.flatMap { $0 }.enumerated()
            .sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
            .map(\.element)

        var byTask: [String: Entry] = [:]
        var pendingClaims: [PairKey: Date] = [:]
        var overheads: [Double] = []

        for log in merged {
            guard let task = log.task else { continue }
            switch log.kind {
            case .claim:
                var entry = byTask[task] ?? Entry(closedMinutes: 0, runningSince: nil, firstClaim: log.at, isClosed: false)
                entry.endAttempt(at: log.at, closed: false)
                entry.runningSince = log.at
                entry.isClosed = false
                byTask[task] = entry
                if let session = log.session { pendingClaims[PairKey(task: task, session: session)] = log.at }
            case .close:
                byTask[task]?.endAttempt(at: log.at, closed: true)
            case .reopen:
                byTask[task]?.endAttempt(at: log.at, closed: false)
                byTask[task]?.isClosed = false     // a reopen un-closes even with no open attempt
            case .stuck, .error:
                byTask[task]?.endAttempt(at: log.at, closed: false)
            case .prompt:
                guard let session = log.session,
                      let claimed = pendingClaims.removeValue(forKey: PairKey(task: task, session: session)) else { continue }
                overheads.append(log.at.timeIntervalSince(claimed) / 60)
            default:
                continue
            }
        }
        return TaskActuals(byTask: byTask, overheadMinutes: Median.lower(overheads))
    }

    /// Minutes spent so far: finished attempts plus the open one.
    public func elapsed(_ task: String, now: Date) -> Double? {
        guard let entry = byTask[task] else { return nil }
        guard let since = entry.runningSince else { return entry.closedMinutes }
        return entry.closedMinutes + now.timeIntervalSince(since) / 60
    }

    /// The finished duration of a closed task, else nil.
    public func actual(_ task: String) -> Double? {
        guard let entry = byTask[task], entry.isClosed else { return nil }
        return entry.closedMinutes
    }

    private struct PairKey: Hashable { var task: String; var session: UUID }
}

extension TaskActuals.Entry {
    /// Ends the open attempt, if any, and counts its time. A close with no open attempt changes nothing.
    fileprivate mutating func endAttempt(at end: Date, closed: Bool) {
        guard let since = runningSince else { return }
        closedMinutes += end.timeIntervalSince(since) / 60
        runningSince = nil
        isClosed = closed
    }
}

enum Median {
    /// The lower median: for an even count, the smaller of the two middle values. nil when empty.
    static func lower(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[(values.count - 1) / 2]
    }
}
