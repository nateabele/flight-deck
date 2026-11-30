import Foundation
import XCTest
@testable import IntakeKit

final class NeedQueueTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)
    private let need = Need(kind: .credential, source: .declared, probe: .env("API_KEY"))

    private func task(_ t: String) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: "Task \(t)", description: "d"))
    }

    private func needOp(_ t: String, title: String = "API key", met: NeedResolution? = nil) -> ChangeOp {
        var n = need
        n.met = met
        return .createBead(NewBead(tempId: t, title: title, description: "d", labels: n.labels, need: n))
    }

    private func tasks(_ ops: [ChangeOp], dropped: [Int: ChangeOp] = [:]) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: ops), graph: nil, dropped: .init(ops: dropped))
    }

    func testPreReleaseNeedsFromChangeSet() throws {
        let set = tasks([task("a"), task("b"), needOp("k"),
                         .addEdge(from: .new("a"), to: .new("k"), kind: .blocks),
                         .addEdge(from: .new("b"), to: .new("k"), kind: .blocks)])
        let items = NeedQueue.items(tasks: set, live: nil)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.id, "new:k")
        XCTAssertEqual(item.opIndex, 2)
        XCTAssertEqual(Set(item.blocks), ["new:a", "new:b"])
        XCTAssertEqual(item.unclaimedBlocked, 2)
        XCTAssertFalse(item.isMet)
        XCTAssertEqual(NeedQueue.unmetCount(items), 1)
    }

    func testWaitingCountOfAChangeSetCountsUnmetNeedCreates() {
        let met = NeedResolution(reason: "pasted", at: at)
        let cs = ChangeSet(graphObservedAt: at, ops: [task("a"), needOp("k1"), needOp("k2", met: met), needOp("k3")])
        XCTAssertEqual(NeedQueue.waitingCount(changeSet: cs), 2)
        XCTAssertEqual(NeedQueue.waitingCount(changeSet: nil), 0)
    }

    func testWaitingCountOfAReleasedIntakeIntersectsTheOpenNeedsWithItsIdMap() {
        let open = [OpenNeed(id: "p-n1", title: "a", need: need), OpenNeed(id: "p-n2", title: "b", need: need),
                    OpenNeed(id: "p-other", title: "c", need: need)]
        XCTAssertEqual(NeedQueue.waitingCount(open: open, releasedIDs: ["p-n1", "p-n2", "p-t1"]), 2)
        XCTAssertEqual(NeedQueue.waitingCount(open: [], releasedIDs: ["p-n1"]), 0)
    }

    private func bead(_ id: String, status: String, labels: [String] = [], assignee: String? = nil,
                      description: String? = nil, closeReason: String? = nil) -> BeadSnapshot {
        BeadSnapshot(id: id, title: "bead \(id)", status: status, assignee: assignee, labels: labels,
                     closeReason: closeReason, description: description)
    }

    func testLiveNeedsFromGraph() throws {
        let desc = NeedBlock.appending(need, to: "Provide the key.")
        let live = GraphSnapshot(beads: [
            "n1": bead("n1", status: "deferred", labels: need.labels, description: desc),
            "n2": bead("n2", status: "closed", labels: need.labels, description: desc, closeReason: "pasted"),
            "t1": bead("t1", status: "open"),
            "t2": bead("t2", status: "in_progress", assignee: "ana"),
            "t3": bead("t3", status: "open", assignee: "bo"),
            "t4": bead("t4", status: "open"),
        ], edges: [DepEdge(dependent: "t1", dependency: "n1"), DepEdge(dependent: "t2", dependency: "n1"),
                   DepEdge(dependent: "t4", dependency: "n2")])
        let items = NeedQueue.items(tasks: tasks([]), live: live)
        let open = try XCTUnwrap(items.first { $0.id == "n1" })
        XCTAssertFalse(open.isMet)
        XCTAssertEqual(Set(open.blocks), ["t1", "t2"])
        XCTAssertEqual(open.unclaimedBlocked, 1)
        let met = try XCTUnwrap(items.first { $0.id == "n2" })
        XCTAssertTrue(met.isMet)
        XCTAssertEqual(met.closeReason, "pasted")
        XCTAssertEqual(items.map(\.id), ["n1", "n2"])
        XCTAssertEqual(NeedQueue.unmetCount(items), 1)
    }

    func testLabeledNeedWithoutBlockStillListed() throws {
        let live = GraphSnapshot(beads: [
            "n1": bead("n1", status: "deferred", labels: ["need", "need:infra"], description: "no block"),
            "n2": bead("n2", status: "deferred", labels: ["need"]),
            "x": bead("x", status: "open", description: NeedBlock.appending(need, to: "")),
        ])
        let items = NeedQueue.items(tasks: tasks([]), live: live)
        XCTAssertEqual(items.map(\.id).sorted(), ["n1", "n2"])
        XCTAssertEqual(items.first { $0.id == "n1" }?.need.kind, .infra)
        XCTAssertEqual(items.first { $0.id == "n2" }?.need.kind, .approval)
        XCTAssertEqual(items.first { $0.id == "n2" }?.need.source, .declared)
    }

    func testOrphanNeedStillListed() throws {
        let items = NeedQueue.items(tasks: tasks([task("a"), needOp("k")]), live: nil)
        XCTAssertEqual(items.map(\.id), ["new:k"])
        XCTAssertEqual(items.first?.blocks, [])
        XCTAssertEqual(items.first?.unclaimedBlocked, 0)
    }

    func testDroppedNeedHidden() {
        let set = tasks([task("a")], dropped: [1: needOp("k")])
        XCTAssertEqual(NeedQueue.items(tasks: set, live: nil), [])
    }

    func testSortedByUnclaimedBlockedThenTitle() {
        let set = tasks([task("a"), task("b"), needOp("x", title: "Zed"), needOp("y", title: "Alpha"), needOp("z", title: "Busy"),
                         .addEdge(from: .new("a"), to: .new("z"), kind: .blocks),
                         .addEdge(from: .new("b"), to: .new("z"), kind: .blocks)])
        XCTAssertEqual(NeedQueue.items(tasks: set, live: nil).map(\.title), ["Busy", "Alpha", "Zed"])
    }

    func testPreReleaseMetNeedIsMet() {
        let set = tasks([needOp("k", met: NeedResolution(reason: "pasted", at: at))])
        let items = NeedQueue.items(tasks: set, live: nil)
        XCTAssertTrue(items[0].isMet)
        XCTAssertEqual(NeedQueue.unmetCount(items), 0)
    }

    func testMetNeedSortsAfterUnmetEvenWithMoreDependents() {
        let set = tasks([task("a"), task("b"), task("c"),
                         needOp("m", title: "Aaa met", met: NeedResolution(reason: "ok", at: at)), needOp("u", title: "Zzz unmet"),
                         .addEdge(from: .new("a"), to: .new("m"), kind: .blocks),
                         .addEdge(from: .new("b"), to: .new("m"), kind: .blocks),
                         .addEdge(from: .new("c"), to: .new("m"), kind: .blocks),
                         .addEdge(from: .new("a"), to: .new("u"), kind: .blocks)])
        let items = NeedQueue.items(tasks: set, live: nil)
        XCTAssertEqual(items.map(\.id), ["new:u", "new:m"])
        XCTAssertEqual(items[1].unclaimedBlocked, 0)
    }

    func testClosedLiveNeedHasNoUnclaimedBlocked() {
        let live = GraphSnapshot(beads: [
            "n": bead("n", status: "closed", labels: need.labels), "t": bead("t", status: "open"),
        ], edges: [DepEdge(dependent: "t", dependency: "n")])
        XCTAssertEqual(NeedQueue.items(tasks: tasks([]), live: live).first?.unclaimedBlocked, 0)
    }
}
