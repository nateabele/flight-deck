import Foundation

// `intake.tasks` — the desktop's Tasks view for one intake, as `flightdeck intake tasks` reads it.
//
//   intake.tasks   {intake, fresh?}   intakeTasks {cid, tasks:{WireIntakeTasks}}
//
// `fresh` is absent unless true (a frame from an older client is the one it has always been).
// Nothing here is sent by the phone: it reads the same tasks through `intake.review`.

/// What the Tasks view shows for an intake in review or released. `review` is the phone's review
/// read verbatim (`WireReleaseReview`: every task with its status, holder, blocker, wave, edges as
/// ids and titles, drift, estimate and actual times, the project ETA and the wave spans), built by
/// the same models the desktop draws from, so there is one copy of that logic. The estimate
/// history is the one thing the desktop's inspector shows that the review does not carry.
public struct WireIntakeTasks: Codable, Equatable, Sendable {
    public var review: WireReleaseReview
    /// Every change to a task's estimate this intake's plans made, oldest first.
    public var estimateHistory: [WireEstimateChange]
    /// Only for a request with `fresh`, and only once released: `fresh` when the live status in
    /// `review` is a read made for this request or kept current by a running watcher; `stale` when
    /// the bounded wait ran out first, so it is the last read an earlier look kept (or none).
    public var liveStatus: String?

    public init(review: WireReleaseReview, estimateHistory: [WireEstimateChange] = [], liveStatus: String? = nil) {
        self.review = review; self.estimateHistory = estimateHistory; self.liveStatus = liveStatus
    }

    private enum CodingKeys: String, CodingKey { case review, estimateHistory, liveStatus }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        review = try c.decode(WireReleaseReview.self, forKey: .review)
        estimateHistory = try c.decodeIfPresent([WireEstimateChange].self, forKey: .estimateHistory) ?? []
        liveStatus = try c.decodeIfPresent(String.self, forKey: .liveStatus)
    }
}

/// One change to a task's estimate (`EstimateChange`): `from` is nil for the first estimate it had.
public struct WireEstimateChange: Codable, Equatable, Sendable {
    public var task: String
    public var from: Int?
    public var to: Int
    /// `plan`, `review`, `intake:<uuid>` or `reestimate:<wave>`.
    public var source: String
    public var reason: String?
    public var at: Date

    public init(task: String, from: Int? = nil, to: Int, source: String, reason: String? = nil, at: Date) {
        self.task = task; self.from = from; self.to = to; self.source = source; self.reason = reason; self.at = at
    }
}
