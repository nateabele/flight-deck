import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The Task inspector's words and link rules, without drawing it.
final class TaskInspectorTests: XCTestCase {
    private let pre = Precondition(status: "open", assignee: nil)
    private let graph = GraphSnapshot(beads: [
        "fd-9": BeadSnapshot(id: "fd-9", title: "Font at surface init", status: "open"),
    ])

    private func create(_ id: String, _ title: String) -> ChangeOp {
        .createBead(NewBead(tempId: id, title: title, priority: 2, description: "d", acceptance: "a"))
    }

    private func set(_ ops: [ChangeOp]) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: ops), graph: graph)
    }

    private func node(_ origin: TaskSet.Origin = .new) -> TaskSet.Node {
        var n = set([create("a", "A")]).nodes[0]
        n.origin = origin
        return n
    }

    private func words(_ badges: [(text: String, color: Color)]) -> [String] { badges.map(\.text) }

    func testOriginWords() {
        let titles = ["fd-3": "Font menu", "new:t1": "Store font"]
        func origin(_ o: TaskSet.Origin) -> String { TaskInspector.origin(o) { titles[$0] ?? $0 } }
        XCTAssertEqual(origin(.new), "New")
        XCTAssertEqual(origin(.followUp(of: "fd-3")), "Follow-up on Font menu")
        XCTAssertEqual(origin(.followUp(of: "new:t1")), "Follow-up on Store font", "never the raw temp id")
        XCTAssertEqual(origin(.edit), "Edit")
        XCTAssertEqual(origin(.reopen), "Reopen")
        XCTAssertEqual(origin(.existing), "Existing")
    }

    /// D4: a follow-up's badge names the task it follows by title, from the set.
    func testFollowUpBadgeNamesItsTargetByTitle() {
        let s = set([create("a", "Store font"), .followUp(tempId: "b", of: "new:a", title: "B", description: "d", pre: pre, estimateMinutes: nil)])
        let b = s.node("new:b")!
        XCTAssertEqual(words(TaskInspector.badges(b, in: s)).first, "Follow-up on Store font")
    }

    /// D4: the id a person sees for a linked task: its shown id, from the plan or the earlier set,
    /// and none for a task not yet created.
    func testShownLinkIDHidesTempIDs() {
        var released = set([create("a", "A"), create("b", "B")])
        released.nodes[0].releasedID = "fd-123"
        XCTAssertEqual(TaskInspector.shownID(of: "new:a", in: released, previous: nil), "fd-123")
        XCTAssertNil(TaskInspector.shownID(of: "new:b", in: released, previous: nil))
        XCTAssertNil(TaskInspector.shownID(of: "new:gone", in: released, previous: nil), "not in either set, still a temp id")
        XCTAssertEqual(TaskInspector.shownID(of: "fd-9", in: released, previous: nil), "fd-9")
    }

    /// D4: the card summary leads with the shown id, and has none for a task not yet created.
    func testSummaryOmitsATempID() {
        var n = node()
        XCTAssertEqual(TaskItemStyle.summary(n), "P2 · task")
        n.releasedID = "fd-123"
        XCTAssertEqual(TaskItemStyle.summary(n), "fd-123 · P2 · task")
        n.id = "fd-9"; n.releasedID = nil
        XCTAssertEqual(TaskItemStyle.summary(n), "fd-9 · P2 · task")
    }

    /// A3: an edit or reopen review dropped on a task kept ops or edges still draw reads as a
    /// dropped change with Restore through `droppedOp`; nothing for a node with none.
    func testDroppedChangeOnAKeptTask() {
        let ops: [ChangeOp] = [
            .createBead(NewBead(tempId: "b", title: "B", description: "d")),
            .editBead(id: "fd-9", set: FieldSet(title: "Renamed"), pre: pre, delivery: nil),
            .reopen(id: "fd-9", reason: "again", pre: pre),
        ]
        var n = set([create("a", "A")]).nodes[0]
        n.id = "fd-9"; n.origin = .existing; n.opIndex = nil
        XCTAssertNil(TaskInspector.droppedChange(n, ops: ops))
        n.droppedOp = 1
        XCTAssertEqual(TaskInspector.droppedChange(n, ops: ops)?.line, "Edit dropped in review")
        XCTAssertEqual(TaskInspector.droppedChange(n, ops: ops)?.op, 1)
        n.droppedOp = 2
        XCTAssertEqual(TaskInspector.droppedChange(n, ops: ops)?.line, "Reopen dropped in review")
        XCTAssertEqual(TaskInspector.droppedChange(n, ops: ops)?.op, 2)
        n.droppedOp = 9
        XCTAssertEqual(TaskInspector.droppedChange(n, ops: ops)?.line, "Edit dropped in review", "an op past the end still offers Restore")
    }

    func testStatusWords() {
        let all: [TaskSet.Status] = [.ready, .blocked, .inProgress, .done, .deferred, .notReleased]
        XCTAssertEqual(all.map(TaskInspector.statusWord),
                       ["Ready", "Blocked", "In progress", "Done", "Deferred", "Not released"])
    }

    /// A task whose swarm agent waits on a person: a red Blocked badge before the status, a red
    /// dot, "blocked" on the card's line; a done task is never marked.
    func testAnAgentBlockedTaskSaysSoOnEveryCard() {
        var released = set([create("a", "A")])
        released.nodes[0].releasedID = "fd-1"
        released.nodes[0].status = .inProgress
        let marked = released.markingAgentBlocked(["fd-1"])
        let n = marked.nodes[0]
        XCTAssertTrue(n.isAgentBlocked)
        XCTAssertEqual(words(TaskInspector.badges(n, in: marked)), ["New", "Blocked", "In progress"])
        XCTAssertEqual(TaskGraphCanvas.cardBadges(n).last?.text, "Blocked")
        XCTAssertEqual(TaskGraphCanvas.dotColor(n), BlockedSection.tint)
        XCTAssertTrue(TaskGraphCanvas.subline(n).contains("blocked"))
        XCTAssertFalse(TaskGraphCanvas.subline(n).contains("in progress"))
        XCTAssertTrue(TaskGraphCanvas.accessibilityLabel(n).contains("blocked, waiting on you"))

        released.nodes[0].status = .done
        XCTAssertFalse(released.markingAgentBlocked(["fd-1"]).nodes[0].isAgentBlocked, "done is done")
        XCTAssertFalse(released.markingAgentBlocked(["new:a"]).nodes[0].isAgentBlocked, "by br's id, not the temp id")
    }

    func testTheBylineSaysWhoAndHowLongAgo() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let blocker = TaskBlocker(task: "fd-1", session: UUID(), agentName: "PinkPelican", summary: "s", form: nil, since: nil)
        XCTAssertEqual(BlockedSection.byline(blocker, now: now), "PinkPelican")
        let dated = TaskBlocker(task: "fd-1", session: UUID(), agentName: "PinkPelican", summary: "s", form: nil,
                                since: now - 2 * 86_400)
        XCTAssertTrue(BlockedSection.byline(dated, now: now).hasPrefix("PinkPelican · "))
        XCTAssertTrue(BlockedSection.byline(dated, now: now).contains("2"))
    }

    func testBadgesAreOriginThenMarksThenStatus() {
        var n = node()
        n.status = .ready
        XCTAssertEqual(words(TaskInspector.badges(n, in: set([create("a", "A")]))), ["New", "Ready"])
        n.tone = .added
        XCTAssertEqual(words(TaskInspector.badges(n, in: set([create("a", "A")]))), ["New", "Added", "Ready"])
        for (tone, word) in [(TaskSet.Tone.removed, "Removed"), (.changed, "Changed"), (.revised, "Revised")] {
            n.tone = tone
            XCTAssertEqual(words(TaskInspector.badges(n, in: set([create("a", "A")])))[1], word)
        }
        n.tone = .none
        n.isDropped = true
        n.drift = .drifted(reason: "moved", suggested: nil)
        n.status = .blocked
        XCTAssertEqual(words(TaskInspector.badges(n, in: set([create("a", "A")]))), ["New", "Dropped in review", "Drifted", "Blocked"])
        n.isDropped = false
        n.drift = .impossible(reason: "gone")
        XCTAssertEqual(words(TaskInspector.badges(n, in: set([create("a", "A")]))), ["New", "Can't apply", "Blocked"])
        n.drift = .holds
        XCTAssertEqual(words(TaskInspector.badges(n, in: set([create("a", "A")]))), ["New", "Blocked"], "a drift that holds is no badge")
    }

    func testDriftLine() {
        XCTAssertNil(TaskInspector.driftLine(nil))
        XCTAssertNil(TaskInspector.driftLine(.holds))
        XCTAssertEqual(TaskInspector.driftLine(.drifted(reason: "now held by ana", suggested: nil)),
                       "Drifted since the plan was made: now held by ana")
        XCTAssertEqual(TaskInspector.driftLine(.impossible(reason: "fd-9 no longer exists")),
                       "Can't be applied: fd-9 no longer exists")
    }

    func testFactsAreTheShortFieldsInOrder() {
        var n = node()
        n.priority = 1; n.type = "task"; n.taskKind = "storage"; n.labels = ["ui", "prefs"]; n.holder = "ana"
        XCTAssertEqual(TaskInspector.facts(n), ["P1", "task", "storage", "labels: ui, prefs", "held by ana"])
        n.priority = nil; n.type = nil; n.taskKind = nil; n.labels = []; n.holder = nil
        XCTAssertEqual(TaskInspector.facts(n), [])
    }

    func testDeliveryReadsRatingThenReason() {
        XCTAssertEqual(TaskInspector.delivery(Delivery(rating: .clarifying, reason: "wording")), "Clarifying: wording")
        XCTAssertEqual(TaskInspector.delivery(Delivery(rating: .scopeChange, reason: "wider")), "Scope change: wider")
        XCTAssertEqual(TaskInspector.delivery(Delivery(rating: .invalidating, reason: "moot")), "Invalidating: moot")
    }

    func testEditedInReviewUsesDisplayNamesInFieldOrder() {
        XCTAssertEqual(TaskInspector.reviewEditedLine([.type, .title, .acceptance, .labels]),
                       "Edited in review: Title, Acceptance, Labels, Type")
        XCTAssertEqual(TaskInspector.reviewEditedLine([.priority, .description]),
                       "Edited in review: Description, Priority")
    }

    func testLinkTitleFallsBackFromPlanToPreviousToId() {
        let old = set([create("a", "A"), create("b", "Was B"),
                       .addEdge(from: .new("a"), to: .new("b"), kind: .blocks)])
        let new = set([create("a", "A")])
        XCTAssertEqual(TaskInspector.title(of: "new:a", in: new, previous: old), "A", "the plan first")
        XCTAssertEqual(TaskInspector.title(of: "new:b", in: new, previous: old), "Was B", "then the earlier set")
        XCTAssertEqual(TaskInspector.title(of: "new:b", in: new, previous: nil), "new:b", "then the raw id")
        XCTAssertEqual(TaskInspector.title(of: "new:zzz", in: new, previous: old), "new:zzz")
    }

    func testOnlyLinksToTasksInThePlanAreEnabled() {
        let new = set([create("a", "A"), create("c", "C")])
        XCTAssertTrue(TaskInspector.isLinkEnabled("new:c", in: new), "an added link's task is in the plan")
        XCTAssertFalse(TaskInspector.isLinkEnabled("new:b", in: new), "a removed link's task is gone")
    }

    // MARK: - Review editing

    func testEditableFieldsByOrigin() {
        XCTAssertEqual(TaskInspector.editableFields(node(.new)), TaskSet.Field.allCases)
        XCTAssertEqual(TaskInspector.editableFields(node(.followUp(of: "fd-3"))), [.title, .description, .estimate])
        XCTAssertEqual(TaskInspector.editableFields(node(.edit)), [.title, .description, .acceptance, .priority, .estimate])
        XCTAssertEqual(TaskInspector.editableFields(node(.reopen)), [])
        XCTAssertEqual(TaskInspector.editableFields(node(.existing)), [])
    }

    /// A new task's fields are its own; an edit's are what it sets, nil where it leaves the task's.
    func testFieldValues() {
        var n = node()
        n.labels = ["ui", "prefs"]
        n.type = "task"
        XCTAssertEqual(TaskInspector.value(.title, of: n), "A")
        XCTAssertEqual(TaskInspector.value(.priority, of: n), "2")
        XCTAssertEqual(TaskInspector.value(.labels, of: n), "ui, prefs")
        XCTAssertEqual(TaskInspector.value(.acceptance, of: n), "a")
        XCTAssertNil(TaskInspector.value(.estimate, of: n))
        n.estimateMinutes = 25
        XCTAssertEqual(TaskInspector.value(.estimate, of: n), "25")
        n.origin = .edit
        n.edits = FieldSet(title: "Renamed", priority: 1, estimateMinutes: 30)
        XCTAssertEqual(TaskInspector.value(.estimate, of: n), "30")
        XCTAssertEqual(TaskInspector.value(.title, of: n), "Renamed")
        XCTAssertEqual(TaskInspector.value(.priority, of: n), "1")
        XCTAssertNil(TaskInspector.value(.description, of: n))
    }

    func testBlankCommitsAsNoneOnlyWhereNoneMeansSomething() {
        XCTAssertNil(TaskInspector.committed("  ", .title, origin: .edit), "an edit's blank title leaves the task's own")
        XCTAssertNil(TaskInspector.committed("", .acceptance, origin: .new), "no acceptance")
        XCTAssertEqual(TaskInspector.committed("", .title, origin: .new), "", "a new task's title is the validator's to refuse")
        XCTAssertEqual(TaskInspector.committed("x", .description, origin: .edit), "x")
        XCTAssertNil(TaskInspector.committed("", .estimate, origin: .new), "no estimate")
        XCTAssertEqual(TaskInspector.committed("45", .estimate, origin: .new), "45")
    }

    func testCascadeLine() {
        XCTAssertEqual(TaskInspector.cascadeLine(dependencies: 3, followUps: 0), "Also drops 3 dependencies")
        XCTAssertEqual(TaskInspector.cascadeLine(dependencies: 1, followUps: 2), "Also drops 1 dependency and 2 follow-ups")
        XCTAssertEqual(TaskInspector.cascadeLine(dependencies: 0, followUps: 1), "Also drops 1 follow-up")
        XCTAssertNil(TaskInspector.cascadeLine(dependencies: 0, followUps: 0))
        // Parent-child and related edges are links, not dependencies.
        XCTAssertEqual(TaskInspector.cascadeLine(dependencies: 2, links: 1, followUps: 1),
                       "Also drops 2 dependencies, 1 link and 1 follow-up")
        XCTAssertEqual(TaskInspector.cascadeLine(dependencies: 0, links: 2, followUps: 0), "Also drops 2 links")
    }

    /// An edit or a reopen drops a change, and says so; a task the plan makes drops the task.
    func testDropWordsSayChangeForAnEditOrReopen() {
        XCTAssertEqual(TaskInspector.dropWords(.edit).button, "Drop This Change…")
        XCTAssertEqual(TaskInspector.dropWords(.reopen).help, "Leave this change out of the release")
        XCTAssertEqual(TaskInspector.dropWords(.new).button, "Drop Task…")
        XCTAssertEqual(TaskInspector.dropWords(.followUp(of: "fd-3")).help, "Leave this task out of the release")
    }

    func testDriftStatusLineSetsThePlanBesideTheLiveTask() {
        XCTAssertEqual(TaskInspector.driftStatusLine(planned: .ready, live: Precondition(status: "in_progress", assignee: "BlueFalcon")),
                       "Ready at triage · now in progress (BlueFalcon)")
        XCTAssertEqual(TaskInspector.driftStatusLine(planned: .blocked, live: Precondition(status: "closed", assignee: nil)),
                       "Blocked at triage · now done")
        XCTAssertNil(TaskInspector.driftStatusLine(planned: .ready, live: nil))
    }

    /// A dropped edge is listed in the group it would be in, seen from either end.
    func testDroppedEdgeGroup() {
        let s = set([create("a", "A"), create("b", "B"),
                     .addEdge(from: .new("a"), to: .new("b"), kind: .blocks),
                     .addEdge(from: .new("a"), to: .new("b"), kind: .parentChild),
                     .addEdge(from: .new("a"), to: .new("b"), kind: .related)])
        let (blocks, part, related) = (s.edges[0], s.edges[1], s.edges[2])
        XCTAssertEqual(TaskInspector.group(of: blocks, at: "new:a"), .dependsOn)
        XCTAssertEqual(TaskInspector.group(of: blocks, at: "new:b"), .neededBy)
        XCTAssertEqual(TaskInspector.group(of: part, at: "new:a"), .childOf)
        XCTAssertEqual(TaskInspector.group(of: part, at: "new:b"), .parentOf)
        XCTAssertEqual(TaskInspector.group(of: related, at: "new:b"), .related)
    }

    /// Depends on X: this depends on X. Needed by X: X depends on this. Child of X: this is X's
    /// child (`TaskSet.parents`). Parent of X: X is this one's child.
    func testLinkGroupsMapToEdges() {
        func e(_ g: TaskInspector.LinkGroup) -> String {
            let edge = TaskInspector.edge(g, this: "me", other: "x")
            return "\(edge.from)>\(edge.to):\(edge.kind.rawValue)"
        }
        XCTAssertEqual(e(.dependsOn), "me>x:blocks")
        XCTAssertEqual(e(.neededBy), "x>me:blocks")
        XCTAssertEqual(e(.childOf), "me>x:parent-child")
        XCTAssertEqual(e(.parentOf), "x>me:parent-child")
        XCTAssertEqual(e(.related), "me>x:related")
        // And each group lists what that edge adds.
        let s = set([create("a", "A"), create("b", "B"),
                     .addEdge(from: .new("a"), to: .new("b"), kind: .parentChild),
                     .addEdge(from: .new("b"), to: .new("a"), kind: .related)])
        XCTAssertEqual(s.parents("new:a").map(\.id), ["new:b"])
        XCTAssertEqual(TaskInspector.edges(.childOf, this: "new:a", other: "new:b", in: s).map(\.opIndex), [2])
        XCTAssertEqual(TaskInspector.edges(.parentOf, this: "new:b", other: "new:a", in: s).map(\.opIndex), [2])
        XCTAssertEqual(TaskInspector.edges(.related, this: "new:a", other: "new:b", in: s).map(\.opIndex), [3], "either way round")
    }

    func testLinkPickerSearchesTitleAndId() {
        let all = [(id: "new:a", title: "Store font size"), (id: "fd-9", title: "Font at surface init"), (id: "fd-12", title: "Settings")]
        XCTAssertEqual(TaskInspector.linkMatches(all, query: "").map(\.id), ["new:a", "fd-9", "fd-12"])
        XCTAssertEqual(TaskInspector.linkMatches(all, query: "FONT").map(\.id), ["new:a", "fd-9"])
        XCTAssertEqual(TaskInspector.linkMatches(all, query: "fd-1").map(\.id), ["fd-12"])
    }

    /// No "bead" in anything review editing says.
    func testReviewEditingWordsSayTask() {
        let words = [TaskInspector.cascadeLine(dependencies: 2, followUps: 1)!, TaskGraphCanvas.linkLabel(target: "X"),
                     TaskGraphCanvas.linkLabel(target: nil)]
            + TaskSet.Field.allCases.map(TaskEditActions.name) + [EdgeKind.blocks, .related, .parentChild].map(TaskEditActions.noun)
        for w in words { XCTAssertFalse(w.localizedCaseInsensitiveContains("bead"), w) }
    }

    /// A drifted task's Send Back… opens with the drift as its note (spec §7.5).
    func testDriftSendBackNote() {
        XCTAssertEqual(TaskInspector.sendBackNote(reason: "claimed since triage", suggested: .scopeChange),
                       "Drifted: claimed since triage. Suggested: Scope change")
        XCTAssertEqual(TaskInspector.sendBackNote(reason: "closed since triage.", suggested: nil), "Drifted: closed since triage.")
    }

    /// With no task selected the inspector sums the set up: tasks and waves, kinds, the existing
    /// tasks it links to, tasks per wave and the longest chain; nothing for review to look at.
    func testSummaryOfASet() {
        let s = set([create("a", "Store"), create("b", "Apply"), create("c", "Menu"),
                     .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
                     .addEdge(from: .new("c"), to: .new("b"), kind: .blocks),
                     .addEdge(from: .new("a"), to: .existing("fd-9"), kind: .blocks)])
        let summary = TaskSetSummary(s)
        // The existing task the store waits on is the graph's first wave, so the waves match its columns.
        XCTAssertEqual(summary.headline, "3 tasks in 4 waves")
        XCTAssertEqual(summary.kinds, "3 new")
        XCTAssertEqual(summary.existingLine, "Links to 1 existing task")
        XCTAssertEqual(summary.perWave, [0, 1, 1, 1])
        XCTAssertEqual(summary.criticalPath, ["new:a", "new:b", "new:c"])
        XCTAssertNil(summary.reviewLine)
    }

    /// A set with nothing waiting on anything is one wave, with no chain to show.
    func testSummaryOfAnEdgelessSet() {
        let summary = TaskSetSummary(set([create("a", "A")]))
        XCTAssertEqual(summary.headline, "1 task")
        XCTAssertEqual(summary.perWave, [1])
        XCTAssertTrue(summary.criticalPath.isEmpty)
        XCTAssertTrue(TaskSetSummary(set([])).perWave.isEmpty)
    }
}
