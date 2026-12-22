import XCTest
import IntakeKit
@testable import FlightDeck

/// The review bar's words (spec §7.1), ported from the release sheet's: its Release button, the
/// counts line and the dropped caption have to count the same things, every row names tasks by
/// title, and a disabled Release says why.
final class ReviewBarModelTests: XCTestCase {
    private let pre = Precondition(status: "open", assignee: nil)

    /// The render the controller caught: 3 new tasks (one a follow-up), 2 edits, 2 dependencies.
    private var ops: [ChangeOp] {
        [
            .createBead(NewBead(tempId: "t1", title: "Technician skills", description: "")),
            .createBead(NewBead(tempId: "t2", title: "Offline check-in", description: "")),
            .followUp(tempId: "t3", of: "fd-9-dsp", title: "Auto-assignment mode", description: "", pre: pre, estimateMinutes: nil),
            .editBead(id: "fd-9-sfr", set: FieldSet(description: "soft"), pre: pre, delivery: nil),
            .reopen(id: "fd-9-dsp", reason: "one more pass", pre: pre),
            .addEdge(from: .new("t2"), to: .new("t1"), kind: .blocks),
            .addEdge(from: .existing("fd-9-sfr"), to: .new("t1"), kind: .blocks),
        ]
    }

    private let titles = ["fd-9-sfr": "Skill match is a soft constraint", "fd-9-dsp": "Dispatch board v1"]
    private let drifted = OpDrift.drifted(reason: "claimed since triage", suggested: .scopeChange)

    private func model(drift: [Int: OpDrift] = [:], dropped: Set<Int> = [], confirmed: Set<Int> = [],
                       titles: [String: String]? = nil, export: PlanExportPreview? = nil,
                       exportRefusal: String? = nil) -> ReviewBarModel {
        ReviewBarModel(ops: ops, drift: drift, dropped: dropped, confirmed: confirmed, titles: titles ?? self.titles,
                       export: export, exportRefusal: exportRefusal)
    }

    func testEtaLineNamesTheCapTheEstimateRanAt() {
        var result = TaskGaugeTests.snapshot(paused: false).result
        let withETA = ReviewBarModel(ops: ops, drift: [:], dropped: [], titles: titles, eta: result)
        XCTAssertEqual(withETA.etaLine, "~1h 45m at 3 agents")
        result.cap = 9
        XCTAssertEqual(ReviewBarModel(ops: ops, drift: [:], dropped: [], titles: titles, eta: result).etaLine,
                       "~1h 45m at 9 agents", "the review's auto cap, not a fixed three")
        XCTAssertNil(model().etaLine, "no estimates, no line")
        let nothingLeft = ReviewBarModel(ops: ops, drift: [:], dropped: [], titles: titles,
                                         eta: TaskGaugeTests.snapshot(paused: false, allDone: true).result)
        XCTAssertNil(nothingLeft.etaLine, "no work left is no ETA, not ~5m")
        XCTAssertEqual(nothingLeft.etaDetails, [])
    }

    func testEtaDetails() {
        var result = TaskGaugeTests.snapshot(paused: false).result
        result.unestimated = 2
        let none = ReviewBarModel(ops: ops, drift: [:], dropped: [], titles: titles, eta: result)
        XCTAssertEqual(none.etaDetails, ["fastest possible: ~1h 45m", "2 tasks without an estimate", "no history yet"])
        result.unestimated = 1
        let calibrated = ReviewBarModel(ops: ops, drift: [:], dropped: [], titles: titles, eta: result,
                                        calibration: EstimateCalibration(sampleCount: 12, ratio: 1.3))
        XCTAssertEqual(calibrated.etaDetails, ["fastest possible: ~1h 45m", "1 task without an estimate",
                                               "calibrated on 12 tasks (1.30×)"])
    }

    /// The button, the summary line, the counts line and the dropped caption tie together: the
    /// button's number is the summary's first number, and what was left out is the caption's. It
    /// once read "Release 7 Tasks" (every op) over "Release 2 tasks" (only `createBead`).
    func testButtonSummaryAndHeaderAgree() {
        let dropped = model(dropped: [1])
        let summary = ReleaseSummary.text(ops, drift: Array(repeating: .holds, count: 7), dropped: [1],
                                          ratings: [:], hasSession: { _ in false })
        XCTAssertEqual(dropped.releaseButton, "Release 2 New Tasks")
        XCTAssertEqual(summary, "2 new tasks · 2 edits · 2 dependencies")
        XCTAssertTrue(summary.hasPrefix(dropped.counts.phrase), "the summary line leads with the button's own count")
        XCTAssertEqual(dropped.countsLine, "2 new tasks · 2 edits · 2 dependencies", "the bar counts what release writes")
        XCTAssertEqual(dropped.droppedLine, "1 dropped")

        let untouched = model()
        XCTAssertEqual(untouched.releaseButton, "Release 3 New Tasks")
        XCTAssertNil(untouched.droppedLine, "nothing left out, nothing to say — there is no selection to count")
    }

    /// Ruling (P2a concern 4): an export the preview says release would refuse blocks the
    /// button, and its help names why. With no refusal the button is free and has no such help.
    func testAnExportRefusalBlocksReleaseAndSaysWhy() {
        let refusal = "docs/plans/pair/ has changes that are not committed."
        let blocked = model(exportRefusal: refusal)
        XCTAssertTrue(blocked.exportBlocksRelease)
        XCTAssertFalse(blocked.canRelease)
        XCTAssertEqual(blocked.releaseHelp, "Release is blocked: \(refusal)")
        let free = model()
        XCTAssertFalse(free.exportBlocksRelease)
        XCTAssertTrue(free.canRelease)
        XCTAssertNil(free.releaseHelp)
    }

    /// A drifted op neither confirmed nor dropped blocks Release (spec §5.5), and the help says
    /// so; confirming or dropping it frees the button. Nothing left to write blocks it too.
    func testDriftAndAnEmptyReleaseBlockAndSayWhy() {
        let open = model(drift: [3: drifted])
        XCTAssertFalse(open.canRelease)
        XCTAssertEqual(open.unresolvedDrift, [3])
        XCTAssertEqual(open.driftCount, "1 drifted")
        XCTAssertEqual(open.releaseHelp, "Release is blocked: 1 task changed since triage. Confirm or drop it first.")
        let two = model(drift: [3: drifted, 4: drifted])
        XCTAssertEqual(two.releaseHelp, "Release is blocked: 2 tasks changed since triage. Confirm or drop them first.")
        XCTAssertEqual(two.driftCount, "2 drifted")

        XCTAssertTrue(model(drift: [3: drifted], confirmed: [3]).canRelease)
        XCTAssertTrue(model(drift: [3: drifted], dropped: [3]).canRelease)
        XCTAssertNil(model(drift: [3: drifted], confirmed: [3]).driftCount, "nothing left to confirm, nothing to click")

        let empty = ReviewBarModel(ops: [ops[0]], drift: [:], dropped: [0], confirmed: [], titles: [:])
        XCTAssertFalse(empty.canRelease)
        XCTAssertEqual(empty.countsLine, "Nothing to write")
        XCTAssertEqual(empty.releaseHelp, "Release is blocked: there is nothing left to write.")
    }

    /// An impossible op is left out exactly like a dropped one, by every count.
    func testImpossibleOpsAreLeftOutEverywhere() {
        let impossible = model(drift: [0: .impossible(reason: "gone")])
        XCTAssertEqual(impossible.releaseButton, "Release 2 New Tasks")
        XCTAssertEqual(impossible.droppedLine, "1 dropped")
        XCTAssertTrue(impossible.canRelease, "an impossible op is skipped, not something to resolve")
        var drift = Array(repeating: OpDrift.holds, count: 7)
        drift[0] = .impossible(reason: "gone")
        XCTAssertEqual(ReleaseSummary.text(ops, drift: drift, dropped: [], ratings: [:], hasSession: { _ in false }),
                       "2 new tasks · 2 edits · 2 dependencies")
    }

    /// With no new task the button still says what it does, singular and without a zero.
    func testButtonWordingWithoutNewTasks() {
        XCTAssertEqual(UIText.releaseButton(ReleaseCounts([ops[0]])), "Release 1 New Task")
        XCTAssertEqual(UIText.releaseButton(ReleaseCounts([ops[3], ops[5]])), "Release Changes")
        XCTAssertEqual(UIText.releaseButton(ReleaseCounts([])), "Release")
    }

    /// Rows name tasks by title — the change set's own title for a task it creates, the live
    /// graph's for one that exists — and never by id (`fd-…-sfr`, `new:t1`), which goes to
    /// the row's help text instead.
    func testRowsNameTasksByTitle() {
        let lines = ops.map(model().line)
        XCTAssertEqual(lines.map(\.text), [
            "Technician skills",
            "Offline check-in",
            "Auto-assignment mode · follow-up to Dispatch board v1",
            "Skill match is a soft constraint",
            "Reopen Dispatch board v1: one more pass",
            "Offline check-in waits on Technician skills",
            "Skill match is a soft constraint waits on Technician skills",
        ])
        for line in lines {
            XCTAssertFalse(line.text.contains("fd-9"), line.text)
            XCTAssertFalse(line.text.contains("new:"), line.text)
        }
        XCTAssertEqual(lines[2].help, "Auto-assignment mode · fd-9-dsp")
        XCTAssertFalse(lines[2].help.contains("new:"), lines[2].help)
        XCTAssertEqual(lines[3].help, "fd-9-sfr")
        XCTAssertTrue(lines[6].help.hasPrefix("fd-9-sfr → "), lines[6].help)
        for line in lines { XCTAssertFalse(line.help.contains("new:"), line.help) }
        // A task the live graph no longer knows falls back to its id rather than to nothing.
        XCTAssertEqual(model(titles: [:]).line(ops[3]).text, "fd-9-sfr")
    }

    /// The edge that waits for release is said in words, not "held".
    func testWaitingEdgeIsFlaggedInWords() {
        XCTAssertTrue(ReviewBarModel.waitsForRelease(ops[6]))
        XCTAssertFalse(ReviewBarModel.waitsForRelease(ops[5]))
        XCTAssertEqual(UIText.waitsForRelease, "waits for release")
    }

    /// The in-progress row's planned delivery, in words: no raw action kinds, no "FD".
    func testPlannedDeliveryInWords() {
        XCTAssertEqual(ReviewBarModel.plannedDelivery(assignee: "BlueFalcon", rating: .scopeChange, reason: "r", hasSession: true),
                       "BlueFalcon: session message")
        XCTAssertEqual(ReviewBarModel.plannedDelivery(assignee: "BlueFalcon", rating: .invalidating, reason: "r", hasSession: true),
                       "BlueFalcon: task taken back + session message")
        XCTAssertEqual(ReviewBarModel.plannedDelivery(assignee: "BlueFalcon", rating: .scopeChange, reason: "r", hasSession: false),
                       "BlueFalcon has no Flight Deck session — task comment only")
        XCTAssertEqual(ReviewBarModel.plannedDelivery(assignee: "BlueFalcon", rating: .clarifying, reason: "r", hasSession: true),
                       "BlueFalcon: notice")
    }

    /// An edit's fields, one line each, in the order the sheet listed them.
    func testFieldDiff() {
        XCTAssertEqual(ReviewBarModel.fieldDiff(FieldSet(title: "T", description: "D", acceptance: "A", priority: 1)),
                       ["title: T", "description: D", "acceptance: A", "priority: 1"])
        XCTAssertEqual(ReviewBarModel.fieldDiff(FieldSet()), [])
    }

    /// The drift count's click walks the drifted tasks in op order and wraps: an edit selects
    /// the task it edits, a drifted edge the task that depends.
    func testNextDriftedTaskWalksAndWraps() {
        let drift: [Int: OpDrift] = [3: drifted, 4: drifted, 6: drifted]
        let set = TaskSet.review(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: ops), graph: nil, drift: drift)
        let bar = model(drift: drift)
        XCTAssertEqual(bar.nextDriftedTask(after: nil, in: set), "fd-9-sfr")
        XCTAssertEqual(bar.nextDriftedTask(after: "fd-9-sfr", in: set), "fd-9-dsp")
        // Op 6 is an edge from fd-9-sfr, already listed: the walk wraps back to the start.
        XCTAssertEqual(bar.nextDriftedTask(after: "fd-9-dsp", in: set), "fd-9-sfr")
        XCTAssertEqual(bar.nextDriftedTask(after: "new:t1", in: set), "fd-9-sfr", "from elsewhere, the first")
        XCTAssertNil(model().nextDriftedTask(after: nil, in: set))
    }

    func testTheBarListsTheFilesAndTheCommit() {
        let preview = PlanExportPreview(paths: ["docs/plans/p/plan.md", "docs/plans/p/visuals/a/README.md"],
                                        commitMessage: "docs: plan p for release")
        XCTAssertEqual(ReviewBarModel(ops: [], drift: [:], dropped: [], titles: [:], export: preview).exportLines,
                       ["Writes 2 files to the repo", "docs/plans/p/plan.md", "docs/plans/p/visuals/a/README.md",
                        "Commits only those paths: docs: plan p for release"])
        XCTAssertEqual(ReviewBarModel(ops: [], drift: [:], dropped: [], titles: [:]).exportLines, [])
        let withRemoval = PlanExportPreview(paths: ["docs/plans/p/plan.md"], commitMessage: "docs: plan p for release",
                                            removed: ["docs/plans/p/visuals/old/a.txt"])
        XCTAssertEqual(ReviewBarModel(ops: [], drift: [:], dropped: [], titles: [:], export: withRemoval).exportLines,
                       ["Writes 1 file to the repo", "docs/plans/p/plan.md",
                        "Removes docs/plans/p/visuals/old/a.txt", "Commits only those paths: docs: plan p for release"])
    }

    /// The review's task set: dropped ops come back as ghosts under their own stable index, the
    /// kept ops keep theirs, drift lands on the task its op made, and an edge from an existing
    /// task to a new one waits for release.
    func testReviewTaskSetKeepsStableIndices() {
        let set = TaskSet.review(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: ops), graph: nil,
                                 drift: [3: drifted], dropped: [2])
        let followUp = set.node("new:t3")
        XCTAssertEqual(followUp?.opIndex, 2)
        XCTAssertEqual(followUp?.isDropped, true)
        XCTAssertEqual(set.node("new:t1")?.isDropped, false)
        XCTAssertEqual(set.node("new:t2")?.opIndex, 1)
        XCTAssertEqual(set.node("fd-9-sfr")?.opIndex, 3)
        XCTAssertEqual(set.node("fd-9-sfr")?.drift, drifted)
        XCTAssertEqual(set.edges.first { $0.opIndex == 6 }?.isHeld, true)
        XCTAssertEqual(set.edges.first { $0.opIndex == 5 }?.isHeld, false)
    }

    /// Send Back… needs a selection, and its help says so (spec §7.5).
    func testSendBackHelpNamesTheSelection() {
        XCTAssertEqual(ReviewBarModel.sendBackHelp(selected: 0), "Select the tasks to send back")
        XCTAssertEqual(ReviewBarModel.sendBackHelp(selected: 1), "Send the selected task back to planning with a note")
        XCTAssertEqual(ReviewBarModel.sendBackHelp(selected: 3), "Send the 3 selected tasks back to planning with a note")
    }

    /// C3: a read taken before the latest edit (a restore, a deleted edge) is not the review of
    /// the plan on screen: Release waits for the read of the current patch.
    func testAReadOfAnEarlierPatchIsNotCurrent() {
        var intake = Intake(projectPath: "/p", intent: "Plan the thing")
        let read = ReleaseReview(intake: intake, drift: [:], summary: "", canRelease: true)
        XCTAssertNotNil(ReviewBarModel.current(read, for: intake))
        intake.droppedOps = [1]
        XCTAssertNil(ReviewBarModel.current(read, for: intake), "the read predates the drop")
        XCTAssertNotNil(ReviewBarModel.current(ReleaseReview(intake: intake, drift: [:], summary: "", canRelease: true), for: intake))
        XCTAssertNil(ReviewBarModel.current(nil, for: intake))
    }

    /// A field br would refuse blocks Release and names the task; a dropped op's doesn't, and a
    /// label br refuses doesn't either, since validation rewrites it.
    func testAFieldTheTaskTrackerRefusesBlocksRelease() {
        let bad: [ChangeOp] = [
            .createBead(NewBead(tempId: "t1", title: "Editor", priority: 7, description: "", labels: ["mlt/editor"])),
            .createBead(NewBead(tempId: "t2", title: "Render", description: "", labels: ["mlt/render"])),
        ]
        let blocked = ReviewBarModel(ops: bad, drift: [:], dropped: [], titles: [:])
        XCTAssertFalse(blocked.canRelease)
        XCTAssertEqual(blocked.releaseHelp,
                       "Release is blocked: the task tracker would refuse \u{201C}Editor\u{201D}: priority 7 is out of range; the task tracker takes 0 to 4. Edit it first.")
        XCTAssertEqual(blocked.trackerProblems.count, 1)
        XCTAssertTrue(ReviewBarModel(ops: bad, drift: [:], dropped: [0], titles: [:]).canRelease)
    }
}
