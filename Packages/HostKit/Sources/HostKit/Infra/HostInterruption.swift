import Foundation

/// The cloud has told this machine it is about to take it back: an EC2 spot interruption
/// notice, or a GCE preemption. Reported in `host.info` and pushed to every controller as a
/// `hostEvent` the moment it appears, so a controller stops scheduling onto a machine that
/// has two minutes (EC2) or thirty seconds (GCE) left, instead of finding out when it drops.
///
/// Plain strings, not enums or a `Date`, because these are relayed verbatim to `flightdeck
/// host info --json` and its scripts: an action a cloud adds later ("hibernate" was one) must
/// pass through a controller built before it, and `time` reads the same in every JSON consumer
/// rather than as a reference-date double.
public struct HostInterruption: Codable, Sendable, Equatable {
    /// What the cloud will do: EC2's `instance-action` `action` verbatim ("terminate",
    /// "stop", "hibernate"), or "preempt" for GCE, which does not say.
    public var action: String
    /// When it will do it, ISO-8601 UTC ("2026-11-09T08:22:00Z"). EC2's own `time`; for GCE,
    /// which gives none, the moment the poller saw `preempted` plus GCE's documented 30 s.
    public var time: String
    /// "aws" | "gcp", the same names `[infra.<name>] cloud` uses.
    public var source: String

    // Explicit raw values: a Swift rename must not change the wire.
    enum CodingKeys: String, CodingKey {
        case action = "action"
        case time = "time"
        case source = "source"
    }

    public init(action: String, time: String, source: String) {
        self.action = action
        self.time = time
        self.source = source
    }

    /// `time` as a date; nil if it is not ISO-8601 (a cloud that changed its format).
    public var date: Date? { Self.parse(time) }

    static func parse(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let d = plain.date(from: text) { return d }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    static func format(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
}
