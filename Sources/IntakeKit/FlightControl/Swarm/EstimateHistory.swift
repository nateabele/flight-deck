import Foundation

/// The wording an estimate was written under, which decides whether the ETA scales it.
public enum EstimateBasis: String, Codable, Sendable {
    /// Before the agent wall-time wording: a person's working days, about ten times the agent's
    /// time. Every line written before `basis` existed reads as this.
    case legacy
    /// Written as agent wall time from task claim to task close (`Triage.estimateRuleText`).
    case agentWallTime
}

/// One change to a task's estimate: what it was, what it became, and who changed it.
public struct EstimateChange: Codable, Equatable, Sendable {
    /// The bead id.
    public var task: String
    public var from: Int?
    public var to: Int
    /// `plan`, `review`, `intake:<uuid>` or `reestimate:<wave>`.
    public var source: String
    public var reason: String?
    public var at: Date
    /// The wording the new estimate was written under; nil in a line written before it existed.
    public var basis: EstimateBasis?

    public init(task: String, from: Int?, to: Int, source: String, reason: String? = nil, at: Date,
                basis: EstimateBasis? = nil) {
        self.task = task; self.from = from; self.to = to
        self.source = source; self.reason = reason; self.at = at; self.basis = basis
    }

    /// `basis`, with a line that has none read as `legacy`.
    public var effectiveBasis: EstimateBasis { basis ?? .legacy }
}

extension EstimateChange {
    /// Written by a wave's re-estimate (`reestimate:<wave>`), not by the plan, the review or an intake.
    public var isReestimate: Bool { source.hasPrefix("reestimate") }
}

/// The append-only record of every estimate a plan set or changed, one JSON object per line in
/// `<intake directory>/estimate-history.jsonl`. It lets a later view ask what a task's estimate
/// was at any moment, not just what it is now.
public struct EstimateHistory: Sendable {
    public let fileURL: URL

    public init(intakeDirectory: URL) {
        fileURL = intakeDirectory.appendingPathComponent("estimate-history.jsonl")
    }

    // ISO-8601 dates, as `SwarmStore` writes its log.
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    public func append(_ changes: [EstimateChange]) throws {
        guard !changes.isEmpty else { return }
        var out = Data()
        for change in changes {
            out.append(try Self.encoder.encode(change))
            out.append(0x0A)
        }
        try LockedAppend.withLockedFile(fileURL) { handle, _ in
            try handle.seekToEnd()
            try handle.write(contentsOf: out)
        }
    }

    /// Every change in file order; a line that does not decode is skipped.
    public func read() -> [EstimateChange] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return LockedAppend.lines(of: data).compactMap { try? Self.decoder.decode(EstimateChange.self, from: $0) }
    }

    /// The latest `to` at or before `date` for `task`; of changes at the same instant, the last
    /// one in file order.
    public static func estimate(of task: String, at date: Date, in changes: [EstimateChange]) -> Int? {
        change(of: task, at: date, in: changes)?.to
    }

    /// The change that set `task`'s estimate as of `date`: the one `estimate(of:at:in:)` reads.
    public static func change(of task: String, at date: Date, in changes: [EstimateChange]) -> EstimateChange? {
        var latest: EstimateChange?
        for change in changes where change.task == task && change.at <= date {
            if latest.map({ change.at >= $0.at }) ?? true { latest = change }
        }
        return latest
    }

    /// The tasks whose estimate in force now was written by a re-estimate: already in agent time,
    /// so the ETA does not scale it again (`ProjectETA.input`).
    public static func reestimatedTasks(in changes: [EstimateChange]) -> Set<String> {
        Set(Set(changes.map(\.task)).filter { task in
            change(of: task, at: .distantFuture, in: changes)?.isReestimate == true
        })
    }
}
