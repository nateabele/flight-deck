import Foundation

/// How much of a task's estimate a coding agent really takes (actual claim-to-close time over the
/// estimate), blended from what has been measured, so a released set's ETA reads agent wall time
/// even before any re-estimate. Planner estimates written before the agent-wall-time wording ran
/// 10-24x long (actual / estimate about 0.07); the ratio corrects them, and once estimates are
/// right it measures about 1 and leaves them alone.
public struct EstimateScale: Equatable, Sendable {
    /// Actual over estimate; `blend` keeps it inside `band`.
    public var ratio: Double
    /// Measured tasks behind the ratio, over every level; 0 for the built-in prior alone.
    public var sampleCount: Int

    public init(ratio: Double, sampleCount: Int) {
        self.ratio = ratio; self.sampleCount = sampleCount
    }

    /// No scaling: estimates read as they are.
    public static let identity = EstimateScale(ratio: 1, sampleCount: 0)

    /// What a legacy estimate is scaled by with nothing measured yet. The measured median was 0.07
    /// on the first four Quarry tasks, but those were the fast ones (still-open tasks suggest 0.1 to
    /// 0.2), so the prior sits above it: a first ETA that is a little long beats one too short.
    public static let builtInRatio = 0.15

    /// The prior for estimates written under `basis`: an agent wall-time estimate is already agent
    /// time, so with nothing measured it is not scaled at all.
    public static func prior(for basis: EstimateBasis) -> Double {
        switch basis { case .legacy: builtInRatio; case .agentWallTime: 1.0 }
    }

    /// The ratio is kept between these. Below 0.03 or above 2 a handful of tasks (a stalled run, a
    /// task that finished in seconds) would be rewriting every estimate rather than correcting
    /// its scale, so the ETA stays within a believable distance of the plan.
    public static let band: ClosedRange<Double> = 0.03...2.0

    /// How many measured tasks weigh as much as the level above them. Three: one task moves a
    /// ratio a quarter of the way, four tasks past half, and thirty almost all the way.
    public static let priorWeight = 3.0

    /// The built-in planning anchor: finished swarm tasks took a median of about 17 minutes, and
    /// most took 8 to 35 (11 closed Quarry and larkOS tasks, 2026-11).
    public static let typicalMinutes = 17
    public static let usualMinutes = 8...35

    /// The ratio for estimates of `basis`, from that basis' prior shrunk toward each level that has
    /// samples of that basis in turn: machine-wide, then the project's, then the running swarm's.
    /// Samples of the other basis are ignored: how long the old wording ran says nothing about the
    /// new one. A level pulls by its sample count against `priorWeight`, so the finest level with
    /// data counts most and a lone sample never decides it. Blended as a geometric mean: a ratio is
    /// a factor, and 0.5 and 2 cancel.
    public static func blend(basis: EstimateBasis = .legacy, machine: [EstimateCalibration.Sample] = [],
                             project: [EstimateCalibration.Sample] = [],
                             swarm: [EstimateCalibration.Sample] = []) -> EstimateScale {
        var logRatio = log(prior(for: basis))
        var counted = 0
        for level in [machine, project, swarm] {
            let ratios = level.filter { $0.basis == basis }.compactMap(ratio(of:))
            guard let median = Median.lower(ratios) else { continue }
            let n = Double(ratios.count)
            logRatio = (priorWeight * logRatio + n * log(median)) / (priorWeight + n)
            counted += ratios.count
        }
        return EstimateScale(ratio: min(max(exp(logRatio), band.lowerBound), band.upperBound), sampleCount: counted)
    }

    /// Actual over estimate for one finished task; nil when either is unusable.
    private static func ratio(of sample: EstimateCalibration.Sample) -> Double? {
        guard sample.estimate > 0, sample.actual.isFinite, sample.actual > 0 else { return nil }
        return sample.actual / Double(sample.estimate)
    }

    /// An estimate's agent-time reading, never under a minute (the least a claim can take).
    public func scaled(_ minutes: Double) -> Double {
        ratio == 1 ? minutes : max(minutes * ratio, 1)
    }
}

/// The two scales and which tasks take which: what `ProjectETA.input` reads. Each task is scaled
/// by the scale of the wording its own estimate was written under, so a set with both (a legacy
/// task a newer intake updated, say) is right for each.
public struct EstimateScaling: Equatable, Sendable {
    public var legacy: EstimateScale
    public var agentWallTime: EstimateScale
    /// The basis of each task's estimate in force (`Node.taskID`); a task not named has `defaultBasis`.
    public var basisByTask: [String: EstimateBasis]
    /// The intake's own basis: what a task with no history line (a plan not yet released) was written under.
    public var defaultBasis: EstimateBasis
    /// Tasks a re-estimate wrote: agent time already, never scaled.
    public var unscaled: Set<String>

    public init(legacy: EstimateScale, agentWallTime: EstimateScale, basisByTask: [String: EstimateBasis] = [:],
                defaultBasis: EstimateBasis = .legacy, unscaled: Set<String> = []) {
        self.legacy = legacy; self.agentWallTime = agentWallTime; self.basisByTask = basisByTask
        self.defaultBasis = defaultBasis; self.unscaled = unscaled
    }

    /// Nothing scaled.
    public static let identity = EstimateScaling(legacy: .identity, agentWallTime: .identity)

    public func basis(of task: String) -> EstimateBasis { basisByTask[task] ?? defaultBasis }

    public func scale(for basis: EstimateBasis) -> EstimateScale {
        switch basis { case .legacy: legacy; case .agentWallTime: agentWallTime }
    }

    /// `minutes`, a task's estimate, in agent time.
    public func scaled(_ minutes: Double, task: String) -> Double {
        unscaled.contains(task) ? minutes : scale(for: basis(of: task)).scaled(minutes)
    }
}
