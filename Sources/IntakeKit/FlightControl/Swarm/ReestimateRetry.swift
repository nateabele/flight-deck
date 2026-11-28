import Foundation

/// How a re-estimate that failed is tried again: a wave gets `maxAttempts` runs in all, the
/// retries spaced by `delays`. A permanently failing run (a harness that cannot start, a plan the
/// estimator cannot answer) so costs at most four runs per wave, not one per refresh, and the
/// last error stays for the released bar to show.
public struct ReestimateRetry: Equatable, Sendable {
    /// Seconds before each retry: a minute, five, fifteen.
    public static let delays: [TimeInterval] = [60, 300, 900]
    public static var maxAttempts: Int { delays.count + 1 }

    /// The wave the count is for.
    public private(set) var wave: Int?
    /// Runs of `wave` that have failed.
    public private(set) var attempts = 0
    public private(set) var lastError: String?

    public init() {}

    /// Records a failed run of `wave`; the seconds to wait before the next, or nil when it has had
    /// its `maxAttempts`. A different wave than the last starts its own count.
    public mutating func failed(wave: Int, message: String) -> TimeInterval? {
        if self.wave != wave { attempts = 0 }
        self.wave = wave
        attempts += 1
        lastError = message
        return attempts < Self.maxAttempts ? Self.delays[attempts - 1] : nil
    }

    /// A run applied: nothing is wrong now.
    public mutating func succeeded() {
        self = ReestimateRetry()
    }
}
