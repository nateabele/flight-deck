import Foundation

/// "Auto" agents-at-once: the most tasks that can be in flight together, which is the number of
/// tasks in the biggest wave of the work the swarm will run. More agents than that would idle, and
/// fewer leave a wave waiting on a free slot. Pure, so the launch sheet, the wire starter, the
/// release staffing and the review ETA all read the one rule.
public enum SwarmAutoCap {
    /// What the launch sheet's stepper allows for the overall cap (and each pool's); `swarm.start`
    /// refuses a cap outside it.
    public static let range = 1...16

    /// The widest wave of `set`'s swarm tasks that are neither dropped nor closed. `only` is the
    /// task ids (`Node.taskID`) of a release: the swarm runs just those. Nil reads a plan nothing
    /// has released yet: every task the release will create. 0 when no such task is left.
    public static func waveWidth(of set: TaskSet, only: Set<String>? = nil) -> Int {
        var perWave: [Int: Int] = [:]
        for node in set.swarmNodes(released: only != nil)
        where node.status != .done && (only?.contains(node.taskID) ?? true) {
            perWave[node.wave, default: 0] += 1
        }
        return perWave.values.max() ?? 0
    }

    /// `width` as the cap a swarm starts with: at least one agent, at most the stepper's top.
    public static func resolve(width: Int) -> Int {
        min(max(width, range.lowerBound), range.upperBound)
    }
}
