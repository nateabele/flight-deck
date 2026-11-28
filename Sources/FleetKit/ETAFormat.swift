import Foundation

/// The ETA text shared by the Mac released bar and the phone cards.
public enum ETAFormat {
    /// "~25m", "~1h", "~2h 45m". Rounds to 5 under 60, to 15 at 60 and above; never below "~5m".
    /// A non-finite value counts as 0.
    public static func duration(_ minutes: Double) -> String {
        let minutes = minutes.isFinite ? minutes : 0
        let step = minutes >= 60 ? 15.0 : 5.0
        let rounded = max(5, Int((minutes / step).rounded(.toNearestOrAwayFromZero) * step))
        if rounded < 60 { return "~\(rounded)m" }
        let (h, m) = rounded.quotientAndRemainder(dividingBy: 60)
        return m == 0 ? "~\(h)h" : "~\(h)h \(m)m"
    }

    public struct Badge: Equatable, Sendable {
        public var text: String
        public var overrun: Bool

        public init(text: String, overrun: Bool) {
            self.text = text
            self.overrun = overrun
        }
    }

    /// Queued: "~25m" (fallback estimate: "~?"). Running: "18m / ~25m" (elapsed floored to
    /// whole minutes, unrounded). Done: "32m (est ~25m)", or "32m" with no estimate. The estimate
    /// is rounded as `duration` rounds it. A non-finite elapsed or actual is not available.
    public static func badge(estimate: Int?, isFallback: Bool, elapsed: Double?, actual: Double?) -> Badge {
        let est = estimate.map { isFallback ? "~?" : duration(Double($0)) }
        if let actual = actual.flatMap(wholeMinutes) {
            let done = "\(actual)m"
            return Badge(text: est.map { "\(done) (est \($0))" } ?? done, overrun: false)
        }
        if let elapsed = elapsed.flatMap(wholeMinutes) {
            let running = "\(elapsed)m"
            // Judged on the minutes shown: "25m / ~25m" is not over.
            let overrun = !isFallback && estimate.map { elapsed > $0 } == true
            return Badge(text: est.map { "\(running) / \($0)" } ?? running, overrun: overrun)
        }
        return Badge(text: est ?? "", overrun: false)
    }

    /// A time taken, as whole minutes: floored, a negative one 0; nil when it is not finite.
    public static func wholeMinutes(_ minutes: Double) -> Int? {
        minutes.isFinite ? Int(max(minutes, 0).rounded(.down)) : nil
    }

    /// "Wave 2 · ~40m"; `span` nil → "Wave 2"; with `total`, "Wave 2 of 3 · ~40m". `wave` is 1-based.
    public static func waveLabel(_ wave: Int, of total: Int? = nil, span: Double?) -> String {
        let label = total.map { "Wave \(wave) of \($0)" } ?? "Wave \(wave)"
        return span.map { "\(label) · \(duration($0))" } ?? label
    }

    /// "4:40 PM" in the given locale and time zone (DateFormatter, timeStyle .short).
    public static func clock(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        // Newer ICU puts a narrow no-break space before AM/PM.
        return formatter.string(from: date).replacingOccurrences(of: "\u{202F}", with: " ")
    }

    /// The released-bar and phone-card line, as in spec §9.1.
    public static func progressLine(remaining: Double, etaAt: Date?, paused: Bool,
                                    reestimatedAfterWave: Int?, reestimating: Bool,
                                    waitingOutside: Int, reestimateError: String? = nil, locale: Locale = .current,
                                    timeZone: TimeZone = .current) -> String {
        let left = duration(remaining)
        var parts = [paused ? "\(left) of work left" : waitingOutside > 0 ? "at least \(left) left" : "\(left) left"]
        if let etaAt, !paused {
            parts.append("done ≈ \(clock(etaAt, locale: locale, timeZone: timeZone))")
        }
        if paused { parts.append("paused") }
        if reestimating {
            parts.append("re-estimating…")
        } else if let reestimatedAfterWave {
            parts.append("re-estimated after wave \(reestimatedAfterWave)")
        }
        if let reestimateError, !reestimateError.isEmpty, !reestimating {
            parts.append("re-estimate failed: \(reestimateError.prefix(80))")
        }
        if waitingOutside > 0 {
            parts.append("waiting on \(waitingOutside) outside task\(waitingOutside == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    /// "~2h 45m at 3 agents"
    public static func reviewLine(minutes: Double, cap: Int) -> String {
        "\(duration(minutes)) at \(cap) agent\(cap == 1 ? "" : "s")"
    }
}
