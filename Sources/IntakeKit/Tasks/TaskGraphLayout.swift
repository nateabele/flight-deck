import CoreGraphics
import Foundation

/// Where the task graph's nodes sit: left to right by wave, top to bottom by an order that
/// keeps lines from crossing, with one band per wave and a route per edge. Pure geometry in
/// graph space; the view pans and zooms it.
public struct TaskGraphLayout: Equatable, Sendable {
    public struct Metrics: Equatable, Sendable {
        public var node = CGSize(width: 180, height: 56)
        public var gap = CGSize(width: 72, height: 20)
        /// The height of the lane a long line takes in a wave it passes through.
        public var lane: CGFloat = 10
        public init() {}
    }

    public struct Band: Equatable, Sendable {
        public var wave: Int
        public var rect: CGRect
    }

    public struct Route: Equatable, Sendable {
        public var edge: TaskSet.Edge
        public var points: [CGPoint]
        /// Spans more than one wave, so it runs through reserved lanes.
        public var isLong = false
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

        // Items are the real nodes and, for an edge spanning k > 1 waves, k - 1 virtual slots: one
        // lane in each wave between, so a long line runs between tasks and never across them.
        // Sorting by id first gives every item a rank, which is the tie-break in every sweep.
        var names = ids.sorted()
        var realCount = names.count
        var routeSlots: [[Int]] = []
        var itemWave = names.map { wave[$0]! }
        let index = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        var before: [[Int]] = Array(repeating: [], count: realCount), after = before
        var virtualNames: [String] = []
        for edge in edges {
            let (early, late) = wave[edge.from]! >= wave[edge.to]! ? (edge.to, edge.from) : (edge.from, edge.to)
            let (lo, hi) = (wave[early]!, wave[late]!)
            var chain = [index[early]!]
            if hi - lo > 1 {
                for w in (lo + 1)..<hi {
                    let id = "\(edge.from)>\(edge.to)#\(w)"
                    virtualNames.append(id)
                    itemWave.append(w)
                    before.append([]); after.append([])
                    chain.append(realCount + virtualNames.count - 1)
                }
            }
            routeSlots.append(Array(chain.dropFirst()))
            chain.append(index[late]!)
            guard hi != lo else { continue }
            // A related edge pulls only the slots between, not the tasks it joins.
            let pullsTasks = edge.kind != .related
            for (prev, next) in zip(chain, chain.dropFirst()) {
                if pullsTasks || next >= realCount { before[next].append(prev) }
                if pullsTasks || prev >= realCount { after[prev].append(next) }
            }
        }
        names += virtualNames
        let rank: [Int] = {
            var r = [Int](repeating: 0, count: names.count)
            for (i, item) in names.indices.sorted(by: { names[$0] < names[$1] }).enumerated() { r[item] = i }
            return r
        }()

        var columns: [Int: [Int]] = [:]
        for item in names.indices.sorted(by: { rank[$0] < rank[$1] }) { columns[itemWave[item], default: []].append(item) }
        let waves = columns.keys.sorted()
        var order = [Double](repeating: 0, count: names.count)
        func number(_ wave: Int) { for (i, item) in columns[wave]!.enumerated() { order[item] = Double(i) } }
        waves.forEach(number)
        func sweep(_ wave: Int, pulledBy neighbours: [[Int]]) {
            var key: [Int: Double] = [:]
            for item in columns[wave]! {
                let near = neighbours[item]
                key[item] = near.isEmpty ? order[item] : near.reduce(0) { $0 + order[$1] } / Double(near.count)
            }
            columns[wave]!.sort { key[$0]! != key[$1]! ? key[$0]! < key[$1]! : rank[$0] < rank[$1] }
            number(wave)
        }
        for round in 0..<sweeps {
            if round % 2 == 0 { for w in waves.dropFirst() { sweep(w, pulledBy: before) } }
            else { for w in waves.dropLast().reversed() { sweep(w, pulledBy: after) } }
        }

        // A task takes its height and a gap; a lane takes only its own height.
        var frames = [CGRect](repeating: .zero, count: names.count)
        var tallest: CGFloat = 0
        for w in waves {
            var y: CGFloat = 0
            let x = CGFloat(w) * (metrics.node.width + metrics.gap.width)
            for item in columns[w]! {
                if item < realCount {
                    frames[item] = CGRect(x: x, y: y, width: metrics.node.width, height: metrics.node.height)
                    y += metrics.node.height
                    tallest = max(tallest, y)
                    y += metrics.gap.height
                } else {
                    frames[item] = CGRect(x: x, y: y, width: metrics.node.width, height: metrics.lane)
                    y += metrics.lane
                    tallest = max(tallest, y)
                }
            }
        }
        var positions: [String: CGRect] = [:]
        for item in 0..<realCount { positions[names[item]] = frames[item] }
        var bounds = positions.values.reduce(CGRect.null) { $0.union($1) }
        if !positions.isEmpty { bounds.size.height = max(bounds.height, tallest - bounds.minY) }
        let realWaves = Set(positions.keys.map { wave[$0]! }).sorted()
        let bands = realWaves.map { w in
            Band(wave: w, rect: CGRect(x: CGFloat(w) * (metrics.node.width + metrics.gap.width) - metrics.gap.width / 2,
                                       y: bounds.minY, width: metrics.node.width + metrics.gap.width, height: bounds.height))
        }

        var routes: [Route] = []
        for (edge, slots) in zip(edges, routeSlots) {
            // Drawn from the earlier task's right edge to the later one's left edge.
            let (early, late) = wave[edge.from]! >= wave[edge.to]! ? (edge.to, edge.from) : (edge.from, edge.to)
            let a = positions[early]!, b = positions[late]!
            let start = CGPoint(x: a.maxX, y: a.midY)
            if wave[early]! == wave[late]! {
                let out = metrics.gap.width / 2
                routes.append(Route(edge: edge, points: [start, CGPoint(x: a.maxX + out, y: a.midY),
                                                         CGPoint(x: b.maxX + out, y: b.midY), CGPoint(x: b.maxX, y: b.midY)]))
                continue
            }
            // Through each lane: in at the column's left, its middle, out at its right, so the
            // slanting part of a line stays in the gaps between columns.
            let lanes = slots.flatMap { item -> [CGPoint] in
                let f = frames[item]
                return [CGPoint(x: f.minX, y: f.midY), CGPoint(x: f.midX, y: f.midY), CGPoint(x: f.maxX, y: f.midY)]
            }
            routes.append(Route(edge: edge, points: [start] + lanes + [CGPoint(x: b.minX, y: b.midY)], isLong: !slots.isEmpty))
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
