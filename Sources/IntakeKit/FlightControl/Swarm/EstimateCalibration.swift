import Foundation

/// How a project's real task durations compare with its estimates, fed back into the planning prompt.
public struct EstimateCalibration: Codable, Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        public var kind: String?
        public var estimate: Int
        public var actual: Double
        public init(kind: String?, estimate: Int, actual: Double) {
            self.kind = kind; self.estimate = estimate; self.actual = actual
        }
    }

    public var sampleCount: Int
    public var ratio: Double                 // median actual/estimate
    public var medianByKind: [String: Double]
    /// Median actual minutes over every sample, kind or not: the measured anchor the planning
    /// prompt gives. nil in a file written before it existed.
    public var medianMinutes: Double?
    /// The project had no finished task of its own, so these are the machine's (every project's):
    /// the prompt says so. nil is a project's own.
    public var machineWide: Bool?

    public init(sampleCount: Int, ratio: Double, medianByKind: [String: Double] = [:], medianMinutes: Double? = nil,
                machineWide: Bool? = nil) {
        self.sampleCount = sampleCount; self.ratio = ratio; self.medianByKind = medianByKind
        self.medianMinutes = medianMinutes; self.machineWide = machineWide
    }

    /// One measured task is enough to make one: the ratio the prompt and the ETA use is blended
    /// toward it by `EstimateScale`, so a short sample counts for little instead of for nothing.
    static let minimumSamples = 1

    public static func from(_ samples: [Sample]) -> EstimateCalibration? {
        let usable = samples.filter { $0.estimate > 0 }
        guard usable.count >= minimumSamples,
              let ratio = Median.lower(usable.map { $0.actual / Double($0.estimate) }) else { return nil }
        let byKind = Dictionary(grouping: usable.filter { $0.kind != nil }, by: { $0.kind! })
        return EstimateCalibration(
            sampleCount: usable.count,
            ratio: ratio,
            medianByKind: byKind.compactMapValues { Median.lower($0.map(\.actual)) },
            medianMinutes: Median.lower(usable.map(\.actual))
        )
    }

    public var promptBlock: String {
        var lines = [
            "## Estimate calibration",
            "\(machineWide == true ? "On this machine" : "In this project"), tasks took \(String(format: "%.2f", ratio))× their estimates (median of \(sampleCount) tasks).",
        ]
        if !medianByKind.isEmpty {
            let kinds = medianByKind.keys.sorted().map { "\($0): \(Int(medianByKind[$0]!.rounded()))" }
            lines.append("Median actual minutes by kind: \(kinds.joined(separator: ", "))")
        }
        lines.append("Adjust your estimates for this.")
        return lines.joined(separator: "\n")
    }
}
