# Task Graph Views and Inline Review Tasks: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task by task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the card-list Task Graph tab and the Review Tasks sheet with one set of task views (Graph with wave bands, Board, Outline, plus an inspector). From review on, these views take over the detail pane. They get review editing, a Revise send-back round, and live status after release.

**Architecture:**
- **Pure layer, in IntakeKit:** `TaskSet`, `TaskSetDiff`, `TaskGraphLayout`, `ReviewAmendments`, and the Revise planner/scope. These are tested in the logic lane.
- **SwiftUI layer, in FlightDeck:** `TaskViewState` (pure, tested), thin views (`TaskGraphCanvas`, `TaskBoardView`, `TaskOutlineView`, `TaskInspector`), and `IntakeService` mutators that persist a `ChangeSetPatch` as `Intake.reviewPatch`.
- **Runner:** gains two stages, `.yourReview` (no agent; it writes the amended set) and `.revise` (a patch round scoped to the chosen tasks). The stateless `TapePlanner` plans them from `Tape.revisions`.

**Tech Stack:** Swift 6, SwiftUI `Canvas`, XCTest. No new packages.

**Spec:** `docs/superpowers/specs/2026-11-01-task-graph-and-review-design.md`

## Global Constraints

- macOS SwiftUI with native `Canvas`. Add no package dependencies; `project.yml` keeps MarkdownUI and HostKit only.
- Pure models live in **IntakeKit** with no AppKit or SwiftUI imports. CoreGraphics and Foundation are fine.
- Users see "task" and "Flight Control", never "bead". The UIText guard test must stay green.
- The graph pans and zooms at 60 fps with 150 nodes and 300 edges. Layout of that size takes < 50 ms, or runs off the main thread. Measure this live.
- Edge semantics: `.addEdge(from: A, to: B, kind: .blocks)` means **A depends on B**, so B is in an earlier wave.
- A status-only change never changes `TaskGraphLayout.topologyHash`.
- Tests:
  - Logic lane: `FD_TEST_FILTER=<Class> ./scripts/test-logic.sh`.
  - App lane: `FD_TEST_FILTER=<Class> ./scripts/test-unit.sh`.
  - The full gate is `./scripts/test-unit.sh`, which runs on the UI-test Mac.
- Render tests follow `TaskGraphRenderTests`: skipped unless `FD_PLANNING_RENDER_DIR` is set; they produce pictures, not assertions.
- Commits are scoped to each task's files only. The working tree has unrelated user changes, so never `git add -A`. End every message with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **A cycle across existing and new tasks.** An edge added in review that closes a loop through `graph.json` edges is refused with `ValidationError.cycle`'s user message. Task 4 tests this.
2. **Stable indices after drops and adds.** Confirming drift on an op, then dropping an unrelated earlier task, must keep the confirmation on the same op. Task 4 tests this through the stable index.
3. **Relaunch mid-review.** `reviewPatch` round-trips through `intake.json`, and an old file with `droppedOps` loads as an equivalent patch. Task 4 tests this.
4. **A Revise patch that touches a locked op.** The patch is refused, the round gets one correction turn, and a second refusal leaves the intake in `.review` with the amended set intact. Task 13 tests this.
5. **Empty and degenerate graphs.** These cases must not crash and must zoom to fit sensibly (FOLLOWUPS:1778-1790):
   - zero tasks (before Encode), which keeps today's "Encode turns the plan into tasks" message;
   - one task;
   - tasks with no edges, which form a single wave.

   Tasks 3 and 7 test them.

---

## Phase A: the pure model (IntakeKit)

### Task 1: `TaskSet`, the one model every view draws

**Files:**
- Create: `Sources/IntakeKit/Tasks/TaskSet.swift`
- Create: `Tests/IntakeKitTests/Tasks/TaskSetTests.swift`
- Reference (do not delete yet): `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskGraphModel.swift` (the logic to port: `load`, `dependencyOrder`, `latestWithChangeSet`, `previousWithChangeSet`)

**Interfaces (produces):**
```swift
public struct TaskSet: Equatable, Sendable {
    public enum Origin: Equatable, Sendable { case new, followUp(of: String), edit, reopen, existing }
    public enum Status: String, Sendable { case ready, blocked, inProgress, done, deferred, notReleased }
    public enum Tone: Equatable, Sendable { case none, added, removed, changed, revised }
    public enum Field: String, Sendable, CaseIterable { case title, description, acceptance, priority, labels, type }
    public struct Node: Equatable, Identifiable, Sendable {
        public var id: String            // "new:<tempId>" or the existing task id
        public var opIndex: Int?         // stable index (Task 4), nil for an existing task only an edge names
        public var origin: Origin
        public var title: String; public var type: String?; public var priority: Int?
        public var labels: [String]; public var taskKind: String?
        public var description: String?; public var acceptance: String?
        public var edits: FieldSet?; public var delivery: Delivery?; public var reason: String?
        public var rawStatus: String?; public var holder: String?
        public var status: Status        // planned (spec §6.3) or live
        public var wave: Int             // 0-based; longest path over .blocks
        public var drift: OpDrift?
        public var isDropped: Bool
        public var tone: Tone
        public var reviewEdited: Set<Field>
    }
    public struct Edge: Hashable, Sendable {
        public var from: String; public var to: String; public var kind: EdgeKind
        public var opIndex: Int?; public var isHeld: Bool; public var isDropped: Bool
    }
    public var nodes: [Node]                // dependency order: a node after every node it depends on
    public var edges: [Edge]
    public init(changeSet: ChangeSet, graph: GraphSnapshot?, drift: [Int: OpDrift] = [:],
                dropped: TaskSet.Dropped = .init(), heldOps: Set<Int> = [],
                reviewEdited: [Int: Set<Field>] = [:], live: [String: BeadSnapshot]? = nil,
                idMap: [String: String] = [:], applied: Set<Int>? = nil)
    public struct Dropped: Equatable, Sendable { public var ops: [Int: ChangeOp]; public init(ops: [Int: ChangeOp] = [:]) }
    public func node(_ id: String) -> Node?
    public func dependsOn(_ id: String) -> [Node]; public func neededBy(_ id: String) -> [Node]
    public func parents(_ id: String) -> [Node]; public func children(_ id: String) -> [Node]
    public func related(_ id: String) -> [Node]   // both directions
    public func upstream(of id: String) -> Set<String>; public func downstream(of id: String) -> Set<String>
    public var waveCount: Int
    public var criticalPath: [String]       // the longest .blocks chain, first wave first; ties by id
    public static func load(checkpoint: Int, loadFile: (Int, String) -> Data?) -> Result<TaskSet, LoadFailure>?
    public enum LoadFailure: Error, Equatable { case unreadable }
    public static func latestWithChangeSet(upTo: Int, tape: Tape, loadFile: (Int, String) -> Data?) -> Int?
    public static func previousWithChangeSet(before: Int, tape: Tape, loadFile: (Int, String) -> Data?) -> Int?
}
```
- `live` and `idMap` (temp id → bead id) switch status to live: `br` status `open` maps to ready or blocked depending on whether any open blocker exists; `in_progress` → inProgress; `closed` → done; `deferred` → deferred.
- `applied` = op indices a partial release applied. A create op outside it gets `.notReleased`.
- A follow-up keeps today's synthetic `related` edge to the task it follows.
- `dropped.ops` lets dropped items render as ghosts with `isDropped = true`.

- [ ] **Step 1: Write the failing tests** in `TaskSetTests`. Reuse the fixture `ChangeSet` from `TaskGraphModelTests`, then add:
  - `testWavesFollowBlocksOnly`: store ← apply ← menu (blocks) plus a parent-child edge from menu to store. Waves are store 0, apply 1, menu 2, and the parent-child edge does not change them.
  - `testExistingNamedOnlyByEdgeIsExistingNode`: `fd-12` gets origin `.existing`, title from `graph.json`, `opIndex == nil`, and `status == .inProgress` from `in_progress`.
  - `testPlannedStatus`: a new task whose only blocker is an existing `closed` task → `.ready`. One blocked by a new task → `.blocked`.
  - `testCriticalPath`: `["new:store","new:apply","new:menu"]`.
  - `testUpstreamDownstream`: `upstream(of:"new:menu") == ["new:apply","new:store","fd-12"]`.
  - `testLiveStatusViaIdMap`: `idMap["store"] = "fd-40"` and `live["fd-40"].status == "closed"` → that node is `.done`, and apply becomes `.ready`.
  - `testPartialReleaseMarksNotReleased`.
  - `testDroppedOpsAreGhosts`.
  - Port every test in `Tests/FlightDeckTests/Intake/Planning/TaskGraphModelTests.swift` that covers links and dependency order.
- [ ] **Step 2: Run them and confirm they fail.** Run `FD_TEST_FILTER=TaskSetTests ./scripts/test-logic.sh`. Expected: compile failure, because `TaskSet` is undefined.
- [ ] **Step 3: Implement `TaskSet`.** Port the build logic from `TaskGraphModel.init`. Waves use iterative longest-path, capped like `DependencyGraphLayout.layout` so a cycle cannot loop forever. Order `nodes` with the ported `dependencyOrder`.
- [ ] **Step 4: Run the tests and confirm they pass.** Same command. Expected: PASS.
- [ ] **Step 5: Commit.** `feat: TaskSet — one task model with waves, planned and live status, critical path, for every task view`

### Task 2: `TaskSetDiff`, the base for Task Changes and "revised"

**Files:**
- Create: `Sources/IntakeKit/Tasks/TaskSetDiff.swift` (port `TaskGraphDiff` and `WordDiff` from `TaskGraphModel.swift:179-336`)
- Create: `Tests/IntakeKitTests/Tasks/TaskSetDiffTests.swift` (port the diff tests from `TaskGraphModelTests`)

**Interfaces:**
- Consumes `TaskSet` (Task 1).
- Produces:
```swift
public struct TaskSetDiff: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case added, removed, changed }
    public struct FieldChange: Equatable, Sendable { public var field: String; public var old: String?; public var new: String? }
    public struct LinkChange: Equatable, Sendable { public var relation: String; public var added: [String]; public var removed: [String] }
    public struct Entry: Equatable, Identifiable, Sendable { public var id: String; public var kind: Kind; public var fields: [FieldChange]; public var links: [LinkChange] }
    public var entries: [Entry]; public var unchangedCount: Int
    public init(from old: TaskSet, to new: TaskSet)
    public func overlay(_ set: TaskSet, changedTone: TaskSet.Tone = .changed) -> TaskSet  // set tones; append removed nodes as isDropped ghosts with tone .removed
}
public enum WordDiff { /* ported unchanged, made public */ }
```

- [ ] **Step 1: Write the failing tests.**
  - The ported diff tests.
  - `testOverlayTonesAddedChangedRemoved`.
  - `testOverlayRevisedTone`: `changedTone: .revised` puts `.revised` on changed nodes.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=TaskSetDiffTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Port the implementation and add `overlay`.**
- [ ] **Step 4: Run and confirm they pass.**
- [ ] **Step 5: Commit.** `feat: TaskSetDiff — Task Changes and the revised mark from one diff, as an overlay on the task set`

### Task 3: `TaskGraphLayout`, layered with wave bands and crossing reduction

**Files:**
- Create: `Sources/IntakeKit/Tasks/TaskGraphLayout.swift`
- Create: `Tests/IntakeKitTests/Tasks/TaskGraphLayoutTests.swift`
- Leave `Flywheel/Observe/DependencyGraphLayout.swift` untouched (spec non-goal).

**Interfaces:**
- Consumes `TaskSet`.
- Produces:
```swift
public struct TaskGraphLayout: Equatable, Sendable {
    public struct Metrics: Equatable, Sendable { public var node = CGSize(width: 180, height: 56); public var gap = CGSize(width: 72, height: 20); public init() {} }
    public struct Band: Equatable, Sendable { public var wave: Int; public var rect: CGRect }
    public struct Route: Equatable, Sendable { public var edge: TaskSet.Edge; public var points: [CGPoint] }
    public var positions: [String: CGRect]   // node frames in graph space, left-to-right by wave
    public var bands: [Band]
    public var routes: [Route]
    public var bounds: CGRect
    public var topologyHash: Int             // hashes node ids + edges only
    public static func make(_ set: TaskSet, metrics: Metrics = .init(), showRelated: Bool = false, showDropped: Bool = false) -> TaskGraphLayout
    public func node(at point: CGPoint) -> String?
    public func edge(near point: CGPoint, tolerance: CGFloat) -> TaskSet.Edge?
}
```
- **Within-wave order:** barycenter over `.blocks` and `.parentChild` neighbours, with 4 alternating left/right sweeps. Ties break by id, so the result is deterministic.
- **Routes:** a straight line from the right edge to the left edge when the waves are adjacent. Otherwise one bend at the gap before the target wave.

- [ ] **Step 1: Write the failing tests.**
  - `testColumnsAreWaves`.
  - `testDeterministic`: two calls give equal results.
  - `testStatusOnlyChangeKeepsHash`.
  - `testEdgeChangeChangesHash`.
  - `testBarycenterReducesCrossings`: a 2×2 crossed fixture → 0 crossings.
  - `testEmptyAndSingleAndEdgeless`: empty → `.zero` bounds and no bands; one node → one band; 5 edgeless nodes → a single wave.
  - `testHitTesting`.
  - `testPerf150Nodes300Edges`: build a seeded random DAG, assert `make` < 50 ms with `XCTClockMetric`, and print the time.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=TaskGraphLayoutTests ./scripts/test-logic.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run and confirm they pass.** Record the measured layout time for the final report.
- [ ] **Step 5: Commit.** `feat: TaskGraphLayout — waves as columns, barycenter ordering, routes and hit testing, stable under status changes`

### Task 4: `ReviewAmendments`, review edits as a persisted patch

**Files:**
- Create: `Sources/IntakeKit/Tasks/ReviewAmendments.swift`
- Modify: `Sources/IntakeKit/Intake.swift`:
  - add `public var reviewPatch: ChangeSetPatch?`;
  - decode legacy `droppedOps` into `reviewPatch.remove`;
  - keep `confirmedDrift` and `ratingOverrides`, now documented as keyed by **stable index**.
- Create: `Tests/IntakeKitTests/Tasks/ReviewAmendmentsTests.swift`

**Stable index rule** (fixes the Review Focus #2 risk): base op *i* keeps index *i*. Op *k* in `patch.add` has index `base.ops.count + k`. A `replace` keeps its index. A `remove` keeps it (the op becomes a dropped ghost).

**Interfaces (produces):**
```swift
public struct ReviewAmendments: Equatable, Sendable {
    public var base: ChangeSet
    public var patch: ChangeSetPatch
    public init(base: ChangeSet, patch: ChangeSetPatch?)
    public var amended: ChangeSet                 // patch applied; precondition: patch is valid
    public var stableIndices: [Int]               // parallel to amended.ops
    public var dropped: TaskSet.Dropped           // stable index → removed op
    public var editedFields: [Int: Set<TaskSet.Field>]
    public var lockedIndices: Set<Int>            // replaced ∪ removed (for Revise scope)
    public func cascade(dropping index: Int) -> [Int]   // the task + edges naming it + follow-ups of it
    public mutating func drop(_ index: Int) -> [Int]   // applies cascade, returns it
    public mutating func restore(_ index: Int)         // restores the task and what its drop cascaded
    public mutating func set(_ field: TaskSet.Field, to value: String?, at index: Int) throws(ReviewEditError)
    public mutating func revert(_ field: TaskSet.Field, at index: Int)
    public mutating func addEdge(from: BeadRef, to: BeadRef, kind: EdgeKind, graph: GraphSnapshot) throws(ReviewEditError)
    public mutating func removeEdge(at index: Int)     // base edge → remove; added edge → delete from patch.add
}
public enum ReviewEditError: Error, Equatable, Sendable {
    case invalid(ValidationError)   // message = ValidationError's user message
    case notEditable                // existing-only node, or a field the op kind doesn't carry
    case duplicateEdge
}
```
- `addEdge` validates the amended set with `ChangeSetValidator.validate(_:against:)` before it commits.
- Deleting an added edge from `patch.add` shifts later added indices. The service (Task 11) then drops `confirmedDrift` and `ratingOverrides` keys ≥ `base.ops.count`. Added edges between new tasks never drift.
- `set` on a field that already equals the base value removes the replacement, the same as a revert.

- [ ] **Step 1: Write the failing tests.**
  - `testDropTaskCascadesEdgesAndFollowUps`.
  - `testRestoreUndoesCascade`.
  - `testStableIndexSurvivesEarlierDrop`.
  - `testAddEdgeRefusesCycleThroughExistingGraph`: the error is `.invalid(.cycle)`.
  - `testAddEdgeRefusesDuplicate`.
  - `testSetFieldOnCreateTask`.
  - `testSetFieldOnExistingOnlyIsNotEditable`.
  - `testRevertRemovesReplacement`.
  - `testLockedIndices`.
  - `testIntakeRoundTripsReviewPatch`.
  - `testLegacyDroppedOpsDecodeToPatch`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=ReviewAmendmentsTests ./scripts/test-logic.sh`.
- [ ] **Step 3: Implement.** Use the existing `ChangeSetPatch.apply(to:)` to build `amended`.
- [ ] **Step 4: Run and confirm they pass.** Also run `FD_TEST_FILTER=IntakeStoreTests,ChangeSetPatchTests ./scripts/test-logic.sh` and confirm PASS.
- [ ] **Step 5: Commit.** `feat: review edits are a ChangeSetPatch on the intake — drops cascade, edges validate, indices stay stable`

## Phase B: read-only views in the planning tabs

### Task 5: `TaskViewState`, the shared view, selection, search and keyboard logic

**Files:**
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskViewState.swift`
- Create: `Tests/FlightDeckTests/Intake/Planning/TaskViewStateTests.swift`

**Interfaces (produces):**
```swift
enum TaskViewMode: String, Codable, CaseIterable { case graph, board, outline }   // titles "Graph", "Board", "Outline"; ⌘1/⌘2/⌘3
enum TaskBoardColumn: CaseIterable { case ready, blocked, inProgress, done, deferred }
struct TaskViewState: Equatable {
    var mode: TaskViewMode
    var selection: Set<String>          // multi only for send-back; primary = `focus`
    var focus: String?
    var search: String
    var showRelated = false, showDropped = false, showCriticalPath = true
    var collapsed: Set<String> = []     // outline
    func matches(_ set: TaskSet) -> Set<String>                 // title/id/label substring, case-insensitive
    func dimmed(_ set: TaskSet) -> Set<String>                  // search non-matches ∪ (focus mode: outside upstream∪downstream∪focus)
    static func columns(_ set: TaskSet) -> [(TaskBoardColumn, [TaskSet.Node])]  // deferred only if non-empty
    static func outline(_ set: TaskSet, collapsed: Set<String>) -> [(node: TaskSet.Node, depth: Int, hasChildren: Bool)]
    mutating func move(_ direction: MoveDirection, in set: TaskSet, layout: TaskGraphLayout?)
    mutating func escape()                                     // clears search first, then selection
    static func defaultMode(for state: IntakeState) -> TaskViewMode   // .board for released/partiallyReleased, else .graph
}
enum MoveDirection { case up, down, left, right }
```

- [ ] **Step 1: Write the failing tests.**
  - `testSearchMatchesTitleIdLabel`.
  - `testFocusDimsOutsideChain`.
  - `testColumnsOmitEmptyDeferred`.
  - `testOutlineTreeAndCollapse`.
  - `testMoveGraphAcrossWaves`.
  - `testMoveBoardWithinAndAcrossColumns`.
  - `testEscapeOrder`.
  - `testDefaultMode`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=TaskViewStateTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run and confirm they pass.**
- [ ] **Step 5: Commit.** `feat: TaskViewState — one selection, search, focus and keyboard model shared by Graph, Board and Outline`

### Task 6: The inspector's task detail

**Files:**
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskInspector.swift`. Move field and link rendering out of `TaskCard`, and the word-diff rendering out of `ChangedTaskCard` in `TaskGraphViews.swift`.
- Modify: `Sources/FlightDeck/Intake/Planning/DetailLayout.swift`:
  - `InspectorMode` gains `.task`, titled "Task".
  - `InspectorContent` gains `.task`.
  - `inspectorModes` offers `.task` whenever tasks exist.
  - `inspector(for:...)` returns `.task` for mode `.task`.
- Test: `Tests/FlightDeckTests/Intake/IntakeDetailViewTests.swift` (the DetailLayout cases).

**Interfaces:**
- Consumes `TaskSet`, `TaskSetDiff.Entry?`, and `TaskViewState.focus`.
- Produces:
```swift
struct TaskInspector: View {
    let set: TaskSet; let id: String?; let diff: TaskSetDiff.Entry?
    var editing: TaskEditActions? = nil         // nil = read-only (Task 12 supplies it)
    var onSelect: (String) -> Void              // a clicked link selects that task
}
```
- Sections: header (title, id, type, priority, labels, kind, and badges for origin, drift and status), description, acceptance, edits and delivery, reason, the five link groups, and the diff. All existing `TaskCard` content must still be shown here.
- No selection shows the placeholder "Select a task to see it here."

- [ ] **Step 1: Write the failing DetailLayout tests.**
  - `testTaskModeOfferedWhenTasksExist`.
  - `testInspectorTaskContent`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=IntakeDetailViewTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Implement `TaskInspector` and the `DetailLayout` changes.**
- [ ] **Step 4: Run and confirm they pass.** Then add the render case `testInspectorRenders` to `TaskGraphRenderTests`.
- [ ] **Step 5: Commit.** `feat: a Task inspector mode — every field, edit, delivery, link and word diff of the selected task, links clickable`

### Task 7: The Graph canvas

**Files:**
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskGraphCanvas.swift`
- Reuse: `Sources/FlightDeck/Flywheel/Observe/DAGCamera.swift` (`fitting`, `transform`, `graphPoint`). Copy the minimap and gesture pattern from `DependencyDAGOverlay.swift`.
- Test: `Tests/FlightDeckTests/Intake/Planning/TaskGraphRenderTests.swift` (render cases)

**Interfaces:**
- Consumes `TaskSet`, `TaskGraphLayout`, `TaskViewState`.
- Produces:
```swift
struct TaskGraphCanvas: View {
    let set: TaskSet; let layout: TaskGraphLayout
    @Binding var state: TaskViewState
    var editing: TaskEditActions? = nil   // Task 12
}
```
- **Draw order:** bands (alternating faint tint, "Wave n" labels at the top, 1-based), then edges, then nodes.
- **Edges:**
  - `blocks`: solid, with an arrowhead at the dependency end.
  - `parentChild`: a thin grey line with no arrowhead.
  - `related`: dotted, and drawn only when `showRelated` is on.
  - Held edges are dashed.
  - Critical-path edges get a 2.5 pt stroke when `showCriticalPath` is on.
- **Nodes:**
  - New tasks: solid.
  - `.existing`: 45% opacity with a dashed outline.
  - `.edit` and `.reopen`: a coloured outline.
  - Dropped: struck through.
  - Tone colours come from `TaskChangeTone`, moved into this file.
  - Below scale 0.55, a node shows its title only.
- **Interaction:**
  - Click selects (⌘ or ⇧ adds to the selection). A click on empty space clears it.
  - Pan and magnify, a minimap, and zoom to fit when the hash changes.
- **Accessibility:** one element per node, labelled "title, id, status, wave n".

- [ ] **Step 1: Add the render cases.**
  - `testGraphRendersWavesAndEdgeKinds`.
  - `testGraphFocusMode`.
  - `testGraph150Nodes`, using the Task 3 seeded generator.
  - `testGraphEmptyAndSingle`.
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Run the renders and look at them.** Run `FD_PLANNING_RENDER_DIR=/tmp/claude-render FD_TEST_FILTER=TaskGraphRenderTests ./scripts/test-unit.sh`, then open the PNGs. Check that the bands line up with the columns, that the edge kinds are distinct, and that the 150-node picture is readable.
- [ ] **Step 4: Commit.** `feat: the Graph view — wave bands, typed edges, ghosts, critical path, focus mode, minimap`

### Task 8: Board and Outline

**Files:**
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskBoardView.swift`
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskOutlineView.swift`
- Test: render cases in `TaskGraphRenderTests`

**Interfaces:**
- Consumes `TaskViewState.columns` and `TaskViewState.outline` (Task 5).
- Produces `TaskBoardView(set:state:)` and `TaskOutlineView(set:state:editing:)`.
  - Board cards show title, id, type, priority, badges and holder. They are not draggable.
  - Outline rows show disclosure, title, id, type, priority, badges, "Wave n" and "⇠ n / ⇢ m".
  - The Outline has Expand All / Collapse All.

- [ ] **Step 1: Add the render cases.** `testBoardRenders`, `testOutlineRenders`.
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Look at the renders.**
- [ ] **Step 4: Commit.** `feat: Board and Outline task views`

### Task 9: `TaskViews` host, used in the planning Task Graph and Task Changes tabs

**Files:**
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskViews.swift`. It holds the toolbar (Graph | Board | Outline segmented control, search field, filter menu, zoom to fit) and the ⌘1/⌘2/⌘3 and ⌘F shortcuts. It switches between the three views and passes the focus to the inspector.
- Modify: `Sources/FlightDeck/Intake/Planning/PlanEditor/PlanSection.swift:385-455`:
  - `loadTasks` builds a `TaskSet`.
  - Task Changes builds `TaskSetDiff(from: previous, to: current).overlay(current)` and offers Graph and Outline only.
  - Selecting a task switches the inspector to `.task`.
- Modify: `Sources/FlightDeck/Intake/IntakeService.swift`. Add a per-intake task view memory next to `drafts`:
  - `func taskViewMode(_ id: UUID) -> TaskViewMode?`
  - `func setTaskViewMode(_ mode: TaskViewMode, for id: UUID)`
- Delete:
  - `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskGraphViews.swift` (anything still needed was moved in Tasks 6–7).
  - `TaskGraphModel.swift`, after pointing every user at `TaskSet`/`TaskSetDiff` (`rg -n 'TaskGraphModel|TaskGraphDiff' Sources Tests` must come back empty).
  - `Tests/FlightDeckTests/Intake/Planning/TaskGraphModelTests.swift`, which was ported in Tasks 1–2.
- Test: `Tests/FlightDeckTests/Intake/ShapingModelTests.swift`, plus a new `testTaskViewModeRemembered` in `IntakeServiceTests`.

- [ ] **Step 1: Write the failing test** `testTaskViewModeRemembered`.
- [ ] **Step 2: Run and confirm it fails.** `FD_TEST_FILTER=IntakeServiceTests/testTaskViewModeRemembered ./scripts/test-unit.sh`.
- [ ] **Step 3: Implement and wire.** Keep the empty-state copy "No tasks yet: Encode turns the plan into tasks."
- [ ] **Step 4: Run** `FD_TEST_FILTER=IntakeServiceTests,ShapingModelTests,TaskGraphRenderTests ./scripts/test-unit.sh` and confirm PASS.
- [ ] **Step 5: Live check.** Build and run the app (the `run` skill) on an intake whose head has a change set. In the Task Graph tab, switch between all three views, click a node and confirm the inspector shows it, and use search and ⌘1–3. Record what you saw.
- [ ] **Step 6: Commit.** `feat: the planning Task Graph and Task Changes tabs draw the task views; the card list is gone`

## Phase C: the takeover from review on

### Task 10: Tasks | Plan takeover, the review bar and the released bar; the sheet is removed

**Files:**
- Modify: `Sources/FlightDeck/Intake/Planning/DetailLayout.swift`:
  - `Section` gains `.tasksOrPlan`, `.reviewBar` and `.releasedBar`.
  - `sections(for:)` for `.review` and `.releasing` returns `[.header, (.clarifications), .tasksOrPlan, .reviewBar]`.
  - `sections(for:)` for `.released` and `.partiallyReleased` returns `[..., .tasksOrPlan, .releasedBar]`.
  - `primaryAction(.review)` returns nil, because Release lives in the review bar.
  - Add `static func showsPlanToggle(preset: Preset?) -> Bool`, false for `.bead`.
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/ReviewBar.swift`. Port from `ReleaseReviewView` + `ReleaseSheetModel`: the counts (`DetailLayout.reviewCounts`), a clickable drift count that selects the next drifted task, a disclosure for export, refusal, visual warnings and carried notes, **Release** with its disabled reason, and a disabled **Send Back…** placeholder (Task 14 turns it on).
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/ReleasedBar.swift`. It holds the current `releasedBody` content (steps applied, error, warnings disclosure), **Run Tasks…** and **Dismiss**. The gauge comes in Task 15.
- Modify: `Sources/FlightDeck/Intake/IntakeDetailView.swift`:
  - Render `.tasksOrPlan` as a segmented Tasks | Plan control. Tasks is the default from review on, and the choice is remembered per intake with `setTaskViewMode`'s store, using a sibling key.
  - Tasks shows `TaskViews`, built from the triage graph + `intake.changeSet` + drift. Plan shows today's final plan section.
  - Delete `reviewBody` and `releasedBody`.
- Modify: `Sources/FlightDeck/Intake/IntakeService.swift:176-238`. `ReleaseReview.drift` becomes `[Int: OpDrift]`, keyed by stable index.
- Delete: `Sources/FlightDeck/Intake/ReleaseReviewView.swift`, `ProjectView.reviewIntakeID` and its `.sheet`, and the stale `ProjectView.swift:11` comment.
- Port `ReleaseSheetModelTests` to `ReviewBarModelTests`.
- Test:
  - `IntakeDetailViewTests`: `testSectionsFromReviewOn`, `testNoPrimaryInReview`, `testPlanToggleHiddenForSingleTask`.
  - `ReviewBarModelTests`, the ported tests.

- [ ] **Step 1: Write and port the failing tests.**
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=IntakeDetailViewTests,ReviewBarModelTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests and confirm they pass.** Then run the UIText guard test class (`rg -n 'class .*UIText.*Tests' Tests` names it) and confirm it passes.
- [ ] **Step 5: Live check.** On an intake in `.review`:
  - the task views take over the detail pane;
  - the toggle reaches the plan and comes back;
  - Release from the bar releases.
- [ ] **Step 6: Commit.** `feat: from review on the task views take over the detail pane, with Tasks | Plan, a review bar and a released bar; the review sheet is gone`

## Phase D: review editing

### Task 11: Service mutators over `reviewPatch`

**Files:**
- Modify: `Sources/FlightDeck/Intake/IntakeService.swift`:
  - Replace `drop(_:op:)`. Keep `confirmDrift` and `setRating`.
  - Add the mutators below.
  - `reviewModel` and `release(_:)` read `ReviewAmendments(base:patch:).amended`.
  - Re-running `reviewModel`, including the export preview, is debounced to 300 ms after the last edit (FOLLOWUPS:2567).
- Test: `Tests/FlightDeckTests/Intake/IntakeServiceReviewEditTests.swift` (new)

**Interfaces:**
- Consumes `ReviewAmendments` (Task 4).
- Produces:
```swift
extension IntakeService {
    func amendments(_ id: UUID) -> ReviewAmendments?
    func dropTask(_ id: UUID, op: Int) -> [Int]                // returns the cascade it applied
    func cascade(_ id: UUID, dropping op: Int) -> [Int]        // preview for the popover
    func restore(_ id: UUID, op: Int)
    func setField(_ id: UUID, op: Int, _ field: TaskSet.Field, _ value: String?) -> ReviewEditError?
    func revertField(_ id: UUID, op: Int, _ field: TaskSet.Field)
    func addEdge(_ id: UUID, from: BeadRef, to: BeadRef, kind: EdgeKind) -> ReviewEditError?
    func removeEdge(_ id: UUID, op: Int)
}
```
- Every mutator works only in `.review`, and is a no-op otherwise.
- Every mutator `save`s, so edits survive a relaunch.
- `removeEdge` on an added edge prunes `confirmedDrift` and `ratingOverrides` keys ≥ `base.ops.count`.
- `finishShaping` sets `reviewPatch = nil` next to the existing resets.

- [ ] **Step 1: Write the failing tests.**
  - `testDropPersistsAndReleaseSkipsIt`: with a `FakeBeadWriter`/fake `br`, the release writes nothing for the dropped ops.
  - `testFieldEditReachesRelease`.
  - `testAddEdgeCycleRefused`.
  - `testMutatorsNoOpOutsideReview`.
  - `testRelaunchKeepsEdits`: reload the service from disk.
  - `testRefusedReleaseKeepsEdits`: a `backTo: .review` failure keeps `reviewPatch`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=IntakeServiceReviewEditTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `FD_TEST_FILTER=IntakeServiceReviewEditTests,IntakeServiceTests,IntakeDeliveryTests ./scripts/test-unit.sh` and confirm PASS.
- [ ] **Step 5: Commit.** `feat: review edits — drop any task with its cascade, edit fields, add and remove dependencies, all saved and released`

### Task 12: Editing UI: inspector fields, link pickers, graph drag and Delete, undo

**Files:**
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskEditActions.swift`
- Modify:
  - `TaskInspector.swift`, for editable fields, link groups with "+" and "−", and drift, rating and send-back rows;
  - `TaskGraphCanvas.swift`, for the drag handle, edge selection and Delete;
  - `TaskOutlineView.swift`, for Delete and the context menu;
  - `TaskViews.swift`, which supplies `editing` in `.review`.
- Test: `Tests/FlightDeckTests/Intake/Planning/TaskEditActionsTests.swift`

**Interfaces:**
- Consumes the Task 11 mutators.
- Produces:
```swift
@MainActor struct TaskEditActions {
    let service: IntakeService; let intakeID: UUID; let undo: UndoManager?
    func drop(_ op: Int); func restore(_ op: Int)
    func cascadePreview(_ op: Int) -> [Int]
    func setField(_ op: Int, _ f: TaskSet.Field, _ v: String?) -> ReviewEditError?
    func revert(_ op: Int, _ f: TaskSet.Field)
    func addEdge(from: String, to: String, kind: EdgeKind) -> ReviewEditError?   // node ids
    func removeEdge(_ op: Int)
    func confirmDrift(_ op: Int); func setRating(_ op: Int, _ r: DeliveryRating)
}
```
- Each call registers its inverse with `undo`, as a single action named after the edit ("Drop Task", "Edit Title", "Add Dependency" and so on).
- **Inspector:**
  - Text fields commit on focus loss or ⌘↩.
  - Description and acceptance get a Markdown preview toggle.
  - An edited field shows "Edited in review" and a revert button.
  - "+" opens a picker over set nodes plus the `graph.json` tasks, searching by title or id.
  - An error shows inline under the field or group, using the `ReviewEditError` message.
- **Drop:** a popover lists the cascade ("Also drops 3 dependencies") before applying.
- **Graph:** dragging the handle from the right edge draws a rubber band. Dropping it on a node calls `addEdge(.blocks)`. A refusal snaps back and shows the message in a transient callout. A clicked edge is selected; Delete removes it.

- [ ] **Step 1: Write the failing tests.**
  - `testUndoRestoresDrop`.
  - `testUndoRevertsField`.
  - `testUndoRemovesAddedEdge`.
  - `testAddEdgeErrorSurfaced`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=TaskEditActionsTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run and confirm they pass.** Add the render case `testInspectorEditing`.
- [ ] **Step 5: Live check.** In `.review`:
  - drop a task and see the cascade;
  - ⌘Z it back;
  - edit a title;
  - drag an edge, and try a cycle to see it refused;
  - Delete an edge;
  - relaunch, and confirm the edits are still there.
- [ ] **Step 6: Commit.** `feat: edit tasks in review — inline fields, link pickers, drag a dependency in the graph, Delete, undo`

## Phase E: Revise / send back

### Task 13: Runner: the `.yourReview` and `.revise` stages

**Files:**
- Modify: `Sources/IntakeKit/Tape.swift`:
  - `Stage` gains `yourReview` and `revise`, appended after `dedup`.
  - `Tape` gains `public var revisions: [Revision]`, decoded with a default of `[]`.
  - `TapeCommand` gains `.revise(Revision)`.
- Modify: `Sources/IntakeKit/TapePlanner.swift`:
  - `sequence(...)` appends, for each revision *k* (1-based), `PlannedRound(stage: .yourReview, round: k, major: false)` then `PlannedRound(stage: .revise, round: k, major: true)`.
  - `apply(.revise)` appends the revision and resets `.reachedReview`/`.paused`/`.stopped`/`.failed` to `.idle`.
- Modify: `Sources/IntakeKit/RoundExecutor.swift`:
  - At `:84-89`, `.yourReview` copies the revision's stored files with no agent.
  - `.revise` calls a new `revise(_:_:_:)` modelled on `polish(_:_:_:)` (`:389`), which:
    - uses the polisher seat, or the encoder when `config.polisher == nil`;
    - uses the prompt `RoundPrompts.revise`;
    - uses the base = the `.yourReview` checkpoint's change set;
    - passes `scope: ReviseScope` to `patchSeat`.
- Modify: `RoundExecutor.patchSeat` (`:556`). Add an optional `scope: ReviseScope?` that rejects through the existing `Rejected` correction turn.
- Modify: `Sources/IntakeKit/RoundPrompts.swift`. Add `static func revise(_ ctx:, changeSetFile:, revision: Revision) -> String`. It has a "Reviewer requests" section with the note and the chosen tasks' ids, titles and all fields. It states that locked ops must not change.
- Modify: the six `Stage` switch sites (`rg -n 'case \.dedup' Sources`):
  - `ShapingModel.swift:366`
  - `BoardModel.swift:447`
  - `NoteVersion.swift:14`
  - `RoundExecutor.swift:431`
  - `PlanSection.swift:108`
  - `ThreadWorkspace.swift:97`

  Labels are "Your review" / "YOUR" and "Revise" / "REV".
- Create: `Sources/IntakeKit/Tasks/ReviseScope.swift`
- Test:
  - `Tests/IntakeKitTests/Intake/TapePlannerReviseTests.swift`
  - `Tests/IntakeKitTests/Tasks/ReviseScopeTests.swift`
  - the cases added to `Tests/IntakeKitTests/Intake/RoundExecutorTests.swift`

**Interfaces (produces):**
```swift
public struct Revision: Codable, Equatable, Sendable {
    public var number: Int              // k, 1-based
    public var note: String
    public var chosen: [String]         // node ids ("new:<t>" or existing id)
    public var locked: Set<Int>         // indices in the review checkpoint's change set that are locked
    public var droppedSignatures: [ChangeOp]  // ops the reviewer dropped; the patch may not add them back
}
public struct ReviseScope: Equatable, Sendable {
    public init(revision: Revision, base: ChangeSet)
    public func problems(_ patch: ChangeSetPatch) -> [String]   // empty = allowed
}
// TapeStore: where the service leaves the review checkpoint's files before sending .revise
extension TapeStore { public func revisionDirectory(_ number: Int) -> URL }   // holds changeset.json + graph.json
```
**ReviseScope rules:**
- `replace` and `remove` may name only ops whose node is in `chosen`, or edges naming a chosen node.
- Neither may name a `locked` index.
- `add` may not contain an op equal to any `droppedSignatures` entry.
- `redirect` may only redirect from a chosen node.

- [ ] **Step 1: Write the failing tests.**
  - `testSequenceAppendsReviewThenRevisePerRevision`.
  - `testReviseCommandClearsReachedReview`.
  - `testNextAfterDedupWithRevisionIsYourReview`.
  - `ReviseScopeTests`: `testAllowsChosen`, `testRefusesUnchosen`, `testRefusesLocked`, `testRefusesReaddingDropped`.
  - `RoundExecutorTests`, using a scripted harness:
    - `testYourReviewCheckpointCopiesFilesNoAgent`.
    - `testReviseUsesEncoderWithoutPolisher`.
    - `testReviseLockedPatchGetsOneCorrectionThenFails`. After the failure the tape status is `.failed` and the review checkpoint is intact.
  - `testOldTapeDecodesWithoutRevisions`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=TapePlannerReviseTests,ReviseScopeTests,RoundExecutorTests ./scripts/test-logic.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the full logic lane** with `./scripts/test-logic.sh` and confirm PASS. The new `Stage` cases must compile everywhere.
- [ ] **Step 5: Commit.** `feat: a Revise round — your review becomes a checkpoint, then one patch round scoped to the tasks you chose, your edits locked`

### Task 14: Send Back in the service and the UI

**Files:**
- Modify: `Sources/FlightDeck/Intake/IntakeService.swift`. Add `func sendBack(_ id: UUID, note: String, chosen: [String]) -> String?`, which returns a refusal message or nil. It:
  1. requires `.review`, a tape, and a non-empty trimmed note;
  2. writes the amended `changeset.json` plus the triage `graph.json` into `tapeStore(id).revisionDirectory(k)`;
  3. calls `appendCommand(.revise(Revision(...)))`, with `locked` = `ReviewAmendments.lockedIndices` mapped to amended indices;
  4. sets the state to `.shaping` and saves;
  5. calls `startRunner(id)`.
- When the next `finishShaping` reaches review, the views use `TaskSetDiff(from: yourReviewCheckpointSet, to: newSet).overlay(changedTone: .revised)` to set the "revised" tone.
- Modify:
  - `ReviewBar.swift`: turn on **Send Back…**, hidden when `DetailLayout.showsPlanToggle(preset:)` is false.
  - `TaskInspector.swift`: add the "Send back…" row, and for a drifted op prefill the note with "Drifted: <reason>. Suggested: <suggested>".
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/SendBackSheet.swift`. It lists the chosen tasks and has a required note field, with Cancel and Send Back.
- Test: `Tests/FlightDeckTests/Intake/IntakeServiceSendBackTests.swift`

- [ ] **Step 1: Write the failing tests.**
  - `testSendBackWritesRevisionAndCommand`.
  - `testSendBackRefusesEmptyNote`.
  - `testSendBackRefusedForSingleTask`.
  - `testEditsSurviveRoundTrip`: send back, have the scripted round return an empty patch, and when the intake reaches review again the new change set still has the edits while `reviewPatch` is nil.
  - `testRevisedToneOnChangedTasks`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=IntakeServiceSendBackTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run and confirm they pass.**
- [ ] **Step 5: Live check.** On a real intake in review, send back one task with a note. Then confirm:
  - the rounds strip shows "Your review" then "Revise";
  - the intake returns to review;
  - Task Changes shows only the round's changes;
  - the revised badges show.
- [ ] **Step 6: Commit.** `feat: Send Back — chosen tasks and a note go to a Revise round, and the next review marks what it changed`

## Phase F: live status after release

### Task 15: `ReleasedTaskWatcher`, live status and the gauge

**Files:**
- Create: `Sources/FlightDeck/Intake/ReleasedTaskWatcher.swift`. It is shaped like `Sources/FlightDeck/Flywheel/Observe/FlywheelWatcher.swift`:
  - registered on `WatchClock`;
  - mtime-gated on the project's `.beads` directory;
  - coalesced;
  - each real change runs one `br list --all --json` through `GraphReader` (`Sources/IntakeKit/GraphReader.swift`);
  - its output is filtered to the released ids.
- Create: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskGauge.swift`. It shows "12 ready · 3 in progress · 2 blocked · 40 done" and a segmented bar. Zero counts are omitted.
- Modify:
  - `ReleasedBar.swift`: add the gauge.
  - `IntakeDetailView.swift`: start the watcher only while a released intake's Tasks view is on screen (`onAppear`/`onDisappear`), and build the `TaskSet` with `live:`, `idMap: release.idMap` and `applied:` for a partial release.
- Test: `Tests/FlightDeckTests/Intake/ReleasedTaskWatcherTests.swift`

**Interfaces:**
```swift
@MainActor final class ReleasedTaskWatcher: ObservableObject {
    @Published private(set) var live: [String: BeadSnapshot]
    init(project: URL, ids: Set<String>, clock: WatchClock?, read: @escaping () async throws -> GraphSnapshot)
    func drain() async; func stop()
}
struct TaskGauge: View { let counts: [TaskSet.Status: Int] }
extension TaskSet { public var statusCounts: [TaskSet.Status: Int] }   // add in IntakeKit + test in TaskSetTests
```

- [ ] **Step 1: Write the failing tests.**
  - `testNoReadWithoutMtimeChange`.
  - `testReadFiltersToReleasedIds`.
  - `testStopHaltsPolling`.
  - `TaskSetTests/testStatusCounts`.
- [ ] **Step 2: Run and confirm they fail.** `FD_TEST_FILTER=ReleasedTaskWatcherTests ./scripts/test-unit.sh` and `FD_TEST_FILTER=TaskSetTests ./scripts/test-logic.sh`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run both and confirm they pass.**
- [ ] **Step 5: Measure live.** With a released intake open, count `br` spawns over 60 s idle and after one `br update`. Use `sudo fs_usage -w -f exec | rg br` or a log counter. Expect 0 spawns while idle and 1 per change. Then the Board shows the change within one watch beat.
- [ ] **Step 6: Commit.** `feat: released intakes show live task status — board columns, node colours, holder and a convergence gauge, polled only on change`

### Task 16: Wrap up: docs, the full gate, live performance

**Files:**
- Modify:
  - `docs/ARCHITECTURE.md`: the task views, `reviewPatch`, and Revise.
  - `docs/HANDOFF-flight-control.md`: remove the delivered ideas and gaps at `:1099` and `:1128`.
  - `docs/FOLLOWUPS.md`: close `:1926` (no graph review UI) and `:2509` (the convergence gauge), note `:1931` as covered by send-back, and add any new follow-ups.

- [ ] **Step 1: Run the full gate.** Run `./scripts/test-unit.sh`. Expected: logic lane PASS, then the app suite PASS. Paste the summary lines.
- [ ] **Step 2: Measure live performance.**
  1. Open the largest real change set available (LarkOS, 95+ tasks) in Graph.
  2. Measure frame time during a continuous pan and pinch with Instruments' SwiftUI or Animation Hitches template, or with `CADisplayLink` hitch logging.
  3. Record the layout ms from a signpost around `TaskGraphLayout.make`.
  4. Report the numbers against 60 fps and 50 ms. Anything that could not be measured gets said plainly.
- [ ] **Step 3: Check the GUI as a person would.** Go through every live-check step from Tasks 9, 10, 12, 14 and 15 on the built app, and take screenshots of each view.
- [ ] **Step 4: Commit the docs.** `docs: task views, inline review, Revise and live status in the architecture, handoff and follow-ups`
