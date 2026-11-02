import CoreGraphics
import Foundation
import XCTest
@testable import IntakeKit

final class TaskGraphLayoutTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    private func task(_ t: String) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: "Task \(t)", priority: 2, description: "d", acceptance: "a", labels: []))
    }

    private func plan(_ ops: [ChangeOp]) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: ops), graph: nil)
    }

    private func blocks(_ a: String, _ b: String) -> ChangeOp { .addEdge(from: .new(a), to: .new(b), kind: .blocks) }

    /// a, b are wave 0; c needs b and d needs a, so the id order draws two lines crossing.
    private var crossed: TaskSet {
        plan([task("a"), task("b"), task("c"), task("d"), blocks("c", "b"), blocks("d", "a")])
    }

    /// Pairs of blocks lines between the same two columns whose ends swap order.
    private func crossings(_ positions: [String: CGRect], _ tasks: TaskSet) -> Int {
        let lines = tasks.edges.filter { $0.kind == .blocks }.compactMap { e -> (from: CGRect, to: CGRect)? in
            guard let from = positions[e.from], let to = positions[e.to] else { return nil }
            return (from, to)
        }
        var count = 0
        for i in lines.indices { for j in lines.indices where j > i {
            guard lines[i].from.minX == lines[j].from.minX, lines[i].to.minX == lines[j].to.minX else { continue }
            if (lines[i].to.midY - lines[j].to.midY) * (lines[i].from.midY - lines[j].from.midY) < 0 { count += 1 }
        } }
        return count
    }

    /// Each wave's tasks stacked in id order: the layout before any crossing reduction.
    private func idOrderPositions(_ tasks: TaskSet) -> [String: CGRect] {
        let m = TaskGraphLayout.Metrics()
        var out: [String: CGRect] = [:]
        for (_, ids) in Dictionary(grouping: tasks.nodes, by: \.wave) {
            for (row, node) in ids.sorted(by: { $0.id < $1.id }).enumerated() {
                out[node.id] = CGRect(x: CGFloat(node.wave) * (m.node.width + m.gap.width),
                                      y: CGFloat(row) * (m.node.height + m.gap.height), width: m.node.width, height: m.node.height)
            }
        }
        return out
    }

    func testColumnsAreWaves() throws {
        let tasks = plan([task("a"), task("b"), task("c"), blocks("b", "a"), blocks("c", "b")])
        let layout = TaskGraphLayout.make(tasks)
        let m = TaskGraphLayout.Metrics()
        for node in tasks.nodes {
            let frame = try XCTUnwrap(layout.positions[node.id])
            XCTAssertEqual(frame.minX, CGFloat(node.wave) * (m.node.width + m.gap.width))
            XCTAssertEqual(frame.size, m.node)
        }
        XCTAssertEqual(layout.bands.map(\.wave), [0, 1, 2])
        for band in layout.bands { XCTAssertEqual(band.rect.height, layout.bounds.height) }
    }

    func testDeterministic() {
        let sample = TaskSet.sample(nodes: 40, edges: 80, seed: 7)
        let tasks = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        XCTAssertEqual(TaskGraphLayout.make(tasks, showRelated: true), TaskGraphLayout.make(tasks, showRelated: true))
    }

    func testStatusOnlyChangeKeepsHash() {
        var tasks = crossed
        let before = TaskGraphLayout.make(tasks)
        tasks.nodes[0].status = .done
        tasks.nodes[1].title = "Renamed"
        tasks.nodes[2].tone = .changed
        let after = TaskGraphLayout.make(tasks)
        XCTAssertEqual(after.topologyHash, before.topologyHash)
        XCTAssertEqual(after.positions, before.positions)
    }

    func testWaveChangeChangesHash() {
        var tasks = crossed
        let before = TaskGraphLayout.make(tasks)
        tasks.nodes[2].wave += 1   // same edges, a column moves
        XCTAssertNotEqual(TaskGraphLayout.make(tasks).topologyHash, before.topologyHash)
    }

    func testDroppedEdgeLaidOutOnlyWhenShown() {
        var tasks = crossed
        tasks.edges[0].isDropped = true
        XCTAssertEqual(TaskGraphLayout.make(tasks).routes.count, 1)
        XCTAssertEqual(TaskGraphLayout.make(tasks, showDropped: true).routes.count, 2)
        XCTAssertNotEqual(TaskGraphLayout.make(tasks).topologyHash, TaskGraphLayout.make(tasks, showDropped: true).topologyHash)
    }

    func testBarycenterNoWorseThanIdOrderOn100Nodes() {
        let sample = TaskSet.sample(nodes: 100, edges: 160, seed: 3)
        let tasks = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        XCTAssertLessThanOrEqual(crossings(TaskGraphLayout.make(tasks).positions, tasks), crossings(idOrderPositions(tasks), tasks))
    }

    func testEdgeChangeChangesHash() {
        let base = TaskGraphLayout.make(crossed).topologyHash
        let more = plan([task("a"), task("b"), task("c"), task("d"), blocks("c", "b"), blocks("d", "a"), blocks("d", "b")])
        XCTAssertNotEqual(TaskGraphLayout.make(more).topologyHash, base)
    }

    func testBarycenterReducesCrossings() {
        let tasks = crossed
        XCTAssertEqual(crossings(TaskGraphLayout.make(tasks).positions, tasks), 0)
    }

    func testEmptyAndSingleAndEdgeless() {
        let empty = TaskGraphLayout.make(plan([]))
        XCTAssertEqual(empty.bounds, .zero)
        XCTAssertTrue(empty.bands.isEmpty)
        XCTAssertEqual(TaskGraphLayout.make(plan([task("a")])).bands.count, 1)
        let edgeless = TaskGraphLayout.make(plan(["a", "b", "c", "d", "e"].map(task)))
        XCTAssertEqual(edgeless.bands.count, 1)
        XCTAssertEqual(edgeless.positions.count, 5)
    }

    func testRoutesAndRelatedAndDropped() throws {
        let tasks = plan([task("a"), task("b"), task("c"), blocks("b", "a"), blocks("c", "a"),
                         .addEdge(from: .new("c"), to: .new("b"), kind: .related)])
        let plain = TaskGraphLayout.make(tasks)
        XCTAssertEqual(plain.routes.count, 2)
        XCTAssertEqual(TaskGraphLayout.make(tasks, showRelated: true).routes.count, 3)
        // c is wave 0 + 1 = 1 (b and c both wait on a): all adjacent, straight lines.
        for route in plain.routes { XCTAssertEqual(route.points.count, 2) }
        let far = plan([task("a"), task("b"), task("c"), blocks("b", "a"), blocks("c", "b"), blocks("c", "a")])
        let longRoute = try XCTUnwrap(TaskGraphLayout.make(far).routes.first { $0.edge.from == "new:c" && $0.edge.to == "new:a" })
        XCTAssertEqual(longRoute.points.count, 3)
        let target = try XCTUnwrap(TaskGraphLayout.make(far).positions["new:c"])
        XCTAssertEqual(longRoute.points[1].x, target.minX - TaskGraphLayout.Metrics().gap.width / 2)
    }

    func testHitTesting() throws {
        let tasks = plan([task("a"), task("b"), blocks("b", "a")])
        let layout = TaskGraphLayout.make(tasks)
        let a = try XCTUnwrap(layout.positions["new:a"])
        XCTAssertEqual(layout.node(at: CGPoint(x: a.midX, y: a.midY)), "new:a")
        XCTAssertNil(layout.node(at: CGPoint(x: a.maxX + 1, y: a.midY)))
        let route = try XCTUnwrap(layout.routes.first)
        let mid = CGPoint(x: (route.points[0].x + route.points[1].x) / 2, y: (route.points[0].y + route.points[1].y) / 2)
        XCTAssertEqual(layout.edge(near: CGPoint(x: mid.x, y: mid.y + 3), tolerance: 5), route.edge)
        XCTAssertNil(layout.edge(near: CGPoint(x: mid.x, y: mid.y + 30), tolerance: 5))
    }

    func testDroppedHiddenUnlessShown() {
        var tasks = crossed
        tasks.nodes[0].isDropped = true
        XCTAssertEqual(TaskGraphLayout.make(tasks).positions.count, 3)
        XCTAssertEqual(TaskGraphLayout.make(tasks, showDropped: true).positions.count, 4)
    }

    func testPerf150Nodes300Edges() {
        let sample = TaskSet.sample(nodes: 150, edges: 300, seed: 42)
        let tasks = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        var best = Double.infinity
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            let layout = TaskGraphLayout.make(tasks, showRelated: true)
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            XCTAssertEqual(layout.positions.count, 150)
        }
        print("TaskGraphLayout.make 150 nodes / 300 edges: \(best) ms (best of 5)")
        XCTAssertLessThan(best, 50)
        measure(metrics: [XCTClockMetric()]) { _ = TaskGraphLayout.make(tasks, showRelated: true) }
    }
}
