import Foundation

/// How a project's real task durations compare with its estimates, fed back into the planning prompt.
public struct EstimateCalibration: Codable, Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        public var kind: String?
        public var estimate: Int
        public var actual: Double
        /// The wording the estimate was written under (`EstimateScale` keeps the two apart).
        public var basis: EstimateBasis
        public init(kind: String?, estimate: Int, actual: Double, basis: EstimateBasis = .legacy) {
            self.kind = kind; self.estimate = estimate; self.actual = actual; self.basis = basis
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
    /// The ratio and count of the samples whose estimates were written as agent wall time, and the
    /// ratio of the legacy ones. `ratio` mixes both, which says nothing useful about either: a
    /// legacy plan ran ten times long and a new one about right. nil in a file written before the
    /// split, which then reads as it always did.
    public var agentWallTimeRatio: Double?
    public var agentWallTimeCount: Int?
    public var legacyRatio: Double?

    public init(sampleCount: Int, ratio: Double, medianByKind: [String: Double] = [:], medianMinutes: Double? = nil,
                machineWide: Bool? = nil, agentWallTimeRatio: Double? = nil, agentWallTimeCount: Int? = nil,
                legacyRatio: Double? = nil) {
        self.sampleCount = sampleCount; self.ratio = ratio; self.medianByKind = medianByKind
        self.medianMinutes = medianMinutes; self.machineWide = machineWide
        self.agentWallTimeRatio = agentWallTimeRatio; self.agentWallTimeCount = agentWallTimeCount
        self.legacyRatio = legacyRatio
    }

    /// One measured task is enough to make one: the ratio the prompt and the ETA use is blended
    /// toward it by `EstimateScale`, so a short sample counts for little instead of for nothing.
    static let minimumSamples = 1

    public static func from(_ samples: [Sample]) -> EstimateCalibration? {
        let usable = samples.filter { $0.estimate > 0 }
        guard usable.count >= minimumSamples,
              let ratio = Median.lower(usable.map { $0.actual / Double($0.estimate) }) else { return nil }
        let agent = usable.filter { $0.basis == .agentWallTime }
        let byKind = Dictionary(grouping: usable.filter { $0.kind != nil }, by: { $0.kind! })
        return EstimateCalibration(
            sampleCount: usable.count,
            ratio: ratio,
            medianByKind: byKind.compactMapValues { Median.lower($0.map(\.actual)) },
            medianMinutes: Median.lower(usable.map(\.actual)),
            agentWallTimeRatio: Median.lower(agent.map { $0.actual / Double($0.estimate) }),
            agentWallTimeCount: agent.count,
            legacyRatio: Median.lower(usable.filter { $0.basis == .legacy }.map { $0.actual / Double($0.estimate) })
        )
    }

    /// What a planning round is told. Only the ratio of estimates written as agent wall time: the
    /// legacy ratio (0.07) would have the planner shrink estimates that are already agent time.
    /// Empty when there is nothing to say (a file from before the split reads as it always did).
    public var promptBlock: String { block(includingLegacy: false) }

    /// `promptBlock`, and for the re-estimator, which sees legacy estimates in the plan, how far
    /// those ran over.
    public var reestimateBlock: String { block(includingLegacy: true) }

    private func block(includingLegacy: Bool) -> String {
        let scope = machineWide == true ? "On this machine" : "In this project"
        var lines = ["## Estimate calibration"]
        if let count = agentWallTimeCount {
            if count > 0, let agentWallTimeRatio {
                lines.append("\(scope), tasks estimated as agent time took \(Self.ratioText(agentWallTimeRatio))× their estimates (median of \(count) tasks).")
            }
            if includingLegacy, let legacyRatio {
                lines.append("Plans written before that wording ran long: their tasks took \(Self.ratioText(legacyRatio))× their estimates.")
            }
        } else {
            lines.append("\(scope), tasks took \(Self.ratioText(ratio))× their estimates (median of \(sampleCount) tasks).")
        }
        let hasRatio = lines.count > 1
        if !medianByKind.isEmpty {
            let kinds = medianByKind.keys.sorted().map { "\($0): \(Int(medianByKind[$0]!.rounded()))" }
            lines.append("Median actual minutes by kind: \(kinds.joined(separator: ", "))")
        }
        guard hasRatio || !medianByKind.isEmpty else { return "" }
        lines.append("Adjust your estimates for this.")
        return lines.joined(separator: "\n")
    }

    private static func ratioText(_ ratio: Double) -> String { String(format: "%.2f", ratio) }
}
