import Foundation

extension TaskSet {
    /// A deterministic random plan for layout performance and render tests: `nodes` new tasks,
    /// `edges` distinct `blocks` edges (each from a later task to an earlier one, so never a
    /// cycle) and a few parent-child edges. The same seed gives the same plan.
    public static func sample(nodes: Int, edges: Int, seed: UInt64) -> (changeSet: ChangeSet, graph: GraphSnapshot) {
        var rng = SplitMix64(state: seed)
        var ops: [ChangeOp] = (0..<nodes).map {
            .createBead(NewBead(tempId: "t\($0)", title: "Task \($0)", priority: Int(rng.next() % 5),
                                description: "Sample task \($0).", acceptance: "It works.", labels: ["sample"]))
        }
        func pair() -> (later: Int, earlier: Int) {
            let a = Int(rng.next() % UInt64(nodes)), b = Int(rng.next() % UInt64(nodes - 1))
            let earlier = min(a, b == a ? b + 1 : b), later = max(a, b == a ? b + 1 : b)
            return (later, earlier)
        }
        guard nodes >= 2 else { return (ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: ops), GraphSnapshot()) }
        var seen = Set<[Int]>()
        let wanted = min(edges, nodes * (nodes - 1) / 2)
        while seen.count < wanted {
            let (later, earlier) = pair()
            if seen.insert([later, earlier]).inserted {
                ops.append(.addEdge(from: .new("t\(later)"), to: .new("t\(earlier)"), kind: .blocks))
            }
        }
        var parented = Set<Int>()
        for _ in 0..<max(1, nodes / 10) {
            let (child, parent) = pair()
            if !seen.contains([child, parent]), parented.insert(child).inserted {
                ops.append(.addEdge(from: .new("t\(child)"), to: .new("t\(parent)"), kind: .parentChild))
            }
        }
        return (ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: ops), GraphSnapshot())
    }
}

/// A small seeded generator, so a sample is the same on every run and every machine.
private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
