import Foundation

/// How far a released plan's waves have got, over the swarm's own tasks (`TaskSet.swarmNodes`): an
/// outside blocker in wave 0 does not make a wave of its own.
public struct WaveProgress: Equatable, Sendable {
    /// The distinct `TaskSet` waves of the swarm's tasks, ascending.
    public var waves: [Int]
    /// The waves in which every swarm task is done or deferred.
    public var completed: Set<Int>
    /// Swarm tasks not done or deferred.
    public var unfinished: Int
    /// The lowest wave not completed.
    public var current: Int?
    /// `current` as a person counts it: the planned wave, 1-based (what the bands label).
    public var displayIndex: Int?
    /// The planned wave count, "wave n of N": the last swarm wave, 1-based.
    public var displayCount: Int { (waves.max() ?? -1) + 1 }

    public static func of(_ set: TaskSet) -> WaveProgress {
        let swarm = set.swarmNodes(released: true)
        let isFinished = { (node: TaskSet.Node) in node.status == .done || node.status == .deferred }
        let waves = Set(swarm.map(\.wave)).sorted()
        let open = Set(swarm.filter { !isFinished($0) }.map(\.wave))
        let current = waves.first(where: open.contains)
        return WaveProgress(waves: waves, completed: Set(waves).subtracting(open),
                            unfinished: swarm.filter { !isFinished($0) }.count,
                            current: current, displayIndex: current.map { $0 + 1 })
    }

    /// The completed waves as a person counts them, from 1, each with its tasks' ids in the project.
    public static func finished(_ set: TaskSet) -> [Int: Set<String>] {
        let completed = of(set).completed
        return Dictionary(grouping: set.swarmNodes(released: true).filter { completed.contains($0.wave) }) { $0.wave + 1 }
            .mapValues { Set($0.compactMap(\.releasedID)) }
    }

    /// Waves to fire now: completed − already, empty when unfinished == 0.
    public func newlyCompleted(since already: Set<Int>) -> Set<Int> {
        unfinished == 0 ? [] : completed.subtracting(already)
    }
}
