import CoreGraphics
import Foundation

/// Where the task graph's nodes sit: left to right by wave, top to bottom by an order that
/// keeps lines from crossing, with one band per wave and a route per edge. Pure geometry in
/// graph space; the view pans and zooms it.
public struct TaskGraphLayout: Equatable, Sendable {
    public struct Metrics: Equatable, Sendable {
        public var node = CGSize(width: 180, height: 56)
        public var gap = CGSize(width: 72, height: 20)
        public init() {}
    }

    public struct Band: Equatable, Sendable {
        public var wave: Int
        public var rect: CGRect
    }

    public struct Route: Equatable, Sendable {
        public var edge: TaskSet.Edge
        public var points: [CGPoint]
    }

    /// Node frames, left to right by wave.
    public var positions: [String: CGRect]
    /// One per wave that has a node, each the full height of the graph.
    public var bands: [Band]
    public var routes: [Route]
    public var bounds: CGRect
    /// Hashes node ids, their waves and laid-out edges (from, to, kind) only: never status, title, tone or drift.
    public var topologyHash: Int

    /// Orders within a wave settle after this many alternating sweeps.
    private static let sweeps = 4

    public static func make(_ set: TaskSet, metrics: Metrics = .init(), showRelated: Bool = false,
                            showDropped: Bool = false) -> TaskGraphLayout {
        let nodes = set.nodes.filter { showDropped || !$0.isDropped }
        let ids = Set(nodes.map(\.id))
        let edges = set.edges.filter {
            (showDropped || !$0.isDropped) && ($0.kind != .related || showRelated) && ids.contains($0.from) && ids.contains($0.to)
        }
        let wave = Dictionary(nodes.map { ($0.id, $0.wave) }, uniquingKeysWith: { a, _ in a })

        // Neighbours that pull a node's order: blocks and parent-child, on either side.
        var before: [String: [String]] = [:], after: [String: [String]] = [:]
        for edge in edges where edge.kind != .related {
            let (low, high) = wave[edge.from]! >= wave[edge.to]! ? (edge.to, edge.from) : (edge.from, edge.to)
            guard wave[low]! != wave[high]! else { continue }
            before[high, default: []].append(low)
            after[low, default: []].append(high)
        }

        var columns: [Int: [String]] = [:]
        for id in ids.sorted() { columns[wave[id]!, default: []].append(id) }
        let waves = columns.keys.sorted()
        var order: [String: Double] = [:]
        func number(_ wave: Int) { for (i, id) in columns[wave]!.enumerated() { order[id] = Double(i) } }
        waves.forEach(number)
        func sweep(_ wave: Int, pulledBy neighbours: [String: [String]]) {
            var key: [String: Double] = [:]
            for id in columns[wave]! {
                let near = neighbours[id] ?? []
                key[id] = near.isEmpty ? order[id]! : near.reduce(0) { $0 + order[$1]! } / Double(near.count)
            }
            columns[wave]!.sort { key[$0]! != key[$1]! ? key[$0]! < key[$1]! : $0 < $1 }
            number(wave)
        }
        for round in 0..<sweeps {
            if round % 2 == 0 { for w in waves.dropFirst() { sweep(w, pulledBy: before) } }
            else { for w in waves.dropLast().reversed() { sweep(w, pulledBy: after) } }
        }

        var positions: [String: CGRect] = [:]
        for w in waves {
            for (row, id) in columns[w]!.enumerated() {
                positions[id] = CGRect(x: CGFloat(w) * (metrics.node.width + metrics.gap.width),
                                       y: CGFloat(row) * (metrics.node.height + metrics.gap.height),
                                       width: metrics.node.width, height: metrics.node.height)
            }
        }
        let bounds = positions.values.reduce(CGRect.null) { $0.union($1) }
        let bands = waves.map { w in
            Band(wave: w, rect: CGRect(x: CGFloat(w) * (metrics.node.width + metrics.gap.width) - metrics.gap.width / 2,
                                       y: bounds.minY, width: metrics.node.width + metrics.gap.width, height: bounds.height))
        }

        let routes = edges.map { edge -> Route in
            // Drawn from the earlier task's right edge to the later one's left edge.
            let (early, late) = wave[edge.from]! >= wave[edge.to]! ? (edge.to, edge.from) : (edge.from, edge.to)
            let a = positions[early]!, b = positions[late]!
            let start = CGPoint(x: a.maxX, y: a.midY)
            if wave[early]! == wave[late]! {
                let out = metrics.gap.width / 2
                return Route(edge: edge, points: [start, CGPoint(x: a.maxX + out, y: a.midY),
                                                  CGPoint(x: b.maxX + out, y: b.midY), CGPoint(x: b.maxX, y: b.midY)])
            }
            let end = CGPoint(x: b.minX, y: b.midY)
            if wave[late]! - wave[early]! == 1 { return Route(edge: edge, points: [start, end]) }
            return Route(edge: edge, points: [start, CGPoint(x: b.minX - metrics.gap.width / 2, y: b.midY), end])
        }

        return TaskGraphLayout(positions: positions, bands: bands, routes: routes,
                               bounds: positions.isEmpty ? .zero : bounds,
                               topologyHash: hash(waves: wave, edges: edges))
    }

    /// The node under `point`, if any.
    public func node(at point: CGPoint) -> String? {
        positions.filter { $0.value.contains(point) }.keys.min()
    }

    /// The edge whose route passes within `tolerance` of `point`; the nearest when several do.
    public func edge(near point: CGPoint, tolerance: CGFloat) -> TaskSet.Edge? {
        var best: (edge: TaskSet.Edge, distance: CGFloat)?
        for route in routes {
            for (p, q) in zip(route.points, route.points.dropFirst()) {
                let d = Self.distance(from: point, toSegment: p, q)
                if d <= tolerance, d < (best?.distance ?? .infinity) { best = (route.edge, d) }
            }
        }
        return best?.edge
    }

    private static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length2 = dx * dx + dy * dy
        let t = length2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// FNV-1a over sorted node ids with their waves and edges, so it does not change from one run to the next.
    private static func hash(waves: [String: Int], edges: [TaskSet.Edge]) -> Int {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ s: String) {
            for byte in s.utf8 { h = (h ^ UInt64(byte)) &* 0x100_0000_01b3 }
            h = (h ^ 0xff) &* 0x100_0000_01b3
        }
        waves.map { "\($0.key)@\($0.value)" }.sorted().forEach(mix)
        mix("|")
        edges.map { "\($0.from)>\($0.to):\($0.kind.rawValue)" }.sorted().forEach(mix)
        return Int(truncatingIfNeeded: h)
    }
}
