# Flight Control Task ETAs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give every Flight Control task an estimate and a projected finish, give each intake a
project ETA (in review, at launch, and while the swarm runs, on Mac and phone), and re-estimate
the unfinished tasks with an agent each time a planned wave completes.

**Architecture:**
- **Estimates:** they come from the planning rounds as a new op field (`estimateMinutes`) and
  are written to `br`'s native `estimated_minutes`.
- **Pure IntakeKit models**, all unit-tested:
  - `ProjectETA`: simulates the swarm's capped ready queue (list scheduling) and gives the
    project ETA and per-task projected start and finish.
  - `TaskActuals`: rebuilds real durations from the swarm logs.
  - `WaveProgress`: finds the planned waves that have completed.
- **`ETACoordinator`** (app, new): watches each intake swarm's live task set. It recomputes the
  ETA on each event and runs a headless estimator seat when a wave completes.
- **Shared text:** one formatter in FleetKit gives the Mac and the phone the same strings.

**Tech Stack:** Swift 6, SwiftUI (macOS, iOS), XCTest, `br` CLI. No new packages.

**Spec:** `docs/superpowers/specs/2026-11-19-flight-control-task-etas-design.md`

## Global Constraints

- No new packages (`project.yml` keeps only its current packages).
- User-visible text says "task" and "Flight Control", never "bead", "flywheel" or "seat"
  (`TerminologyGuardTests`).
- **Display:**
  - Always prefix an estimate with "~".
  - Round to 5 min under 60 min and to 15 min at 60 min and above. A value never shows as
    less than "~5m".
- **Estimates:**
  - Integer minutes, 1–1440. The meaning is wall-clock minutes for one agent from claim to
    close.
  - A pause does not stop the clock, and neither does time the app is not running.
- **Old data:** `intake.json`, `changeset.json`, `graph.json` and wire payloads written without
  the new fields decode unchanged (`nil` or empty).
- **Phone wire:** every new field is `Optional`, with a `nil` default in the memberwise init.
  There is no wire version bump (`Wire.swift:485` convention).
- **Tests:**
  - IntakeKit and FleetKit tests: `FD_TEST_FILTER=<Classes> ./scripts/test-logic.sh`. This exits
    non-zero on failure.
  - App-hosted FlightDeckTests: `FD_TEST_FILTER=<Classes> ./scripts/test-unit.sh`.
  - Phone: `./scripts/test-ios.sh`.
- **Perf (CLAUDE.md):** measure live, with the numbers reported, before you claim perf. The
  simulation must take under 5 ms for 150 tasks on the main thread.
- **Workflow:** before a Release build after merges, run `xcodegen` in the main checkout. The
  xcodeproj is ignored.

## Review Focus

1. **No estimates at all** (an intake planned before this change). No ETA chip anywhere, no
   badges, no crash, and no estimator run. Test: Task 5 `testNoEstimatesGivesNoETA`, Task 11
   `testAnIntakeWithoutEstimatesNeverReestimates`.
2. **A cycle, or a dependency that can never close** (an outside blocker that is deferred, or a
   reopened task). The simulation must finish, not loop. Test: Task 5
   `testADeadlockReleasesTheFirstRemainingTaskInOrder`.
3. **App relaunch mid-swarm.** The swarm comes back paused. Waves already re-estimated must not
   fire again. Actuals span the downtime. Test: Task 11 `testAWaveFiresOnceAcrossARelaunch`;
   Task 6 `testAnAttemptSpansAnAppRestart`.
4. **A reopened task** (closed, then reopened by a person). Its attempts sum, its wave stops
   being complete, and a wave already recorded does not refire. Test: Task 6
   `testAReopenStartsANewAttemptAndActualsSum`; Task 9
   `testAWaveThatReopensIsNotCompleteButStaysRecorded`.
5. **An estimator total below the elapsed time** for an in-progress task. The remaining time is
   clamped and never negative. Test: Task 5 `testAnOverrunningTaskKeepsAFloorOfWork`.

---

## File map

- **IntakeKit (pure):**
  - `Tasks/ProjectETA.swift`: simulation, critical-path floor and input builder.
  - `Tasks/WaveProgress.swift`
  - `FlightControl/Swarm/TaskActuals.swift`
  - `FlightControl/Swarm/EstimateHistory.swift`: the `EstimateChange` model and the jsonl store.
  - `FlightControl/Swarm/EstimateCalibration.swift`
  - `Reestimate.swift`: prompt, schema, validator and correction.
- **FleetKit:** `ETAFormat.swift` (every user-visible ETA string, shared by Mac and phone).
- **FlightDeck (app):**
  - `FlightControl/ETA/ETACoordinator.swift`
  - `FlightControl/ETA/ETASnapshot.swift`
  - `Intake/IntakeService+Reestimate.swift`
  - `Intake/IntakeService+ETA.swift`: the released `TaskSet` builder, calibration and review ETA.
- **Phone:** `Sources/FlightDeckMobile/ReleasedProgressCard.swift` and
  `ReleasedProgressModel.swift`.

---

### Task 1: The `estimateMinutes` field through the planning model and schema

**Files:**
- Modify: `Sources/IntakeKit/ChangeSet.swift`:
  - `FieldSet` L37–46;
  - `NewBead` L80–110;
  - the `ChangeOp.followUp` case L116;
  - the Codable `Key` and decode/encode L130–213.
- Modify: `Sources/IntakeKit/Triage.swift`:
  - `op` L29–47 (top-level `required`/`properties`, and the `set` object's `required`/`properties`);
  - `changeSetRulesText` L219–258.
- Modify: `Sources/IntakeKit/ApplyPlanner.swift:48-49`. The follow-up's `NewBead` must carry the
  estimate.
- Modify: `Sources/IntakeKit/ChangeSetPatch.swift:83-98`. A `replace` of a `createBead` whose
  `estimateMinutes` is nil keeps the old value, as `visualRefs` and `archRefs` do.
- Modify: `Sources/IntakeKit/ChangeSetValidator.swift`:
  - new `ValidationError.estimateOutOfRange(op: Int, minutes: Int)`, with `message` and
    `userMessage`;
  - the check in the per-op loop at L78 (createBead), L115 (editBead `set`) and L124 (followUp).
- Modify: every `.followUp(` pattern site listed below (mechanical: add one trailing binding).
- Regenerate: `Tests/FlightDeckTests/Fixtures/Intake/triage-schema.json`.
- Test: `Tests/IntakeKitTests/Intake/ChangeSetCodingTests.swift`, `ChangeSetValidatorTests.swift`,
  `ChangeSetPatchTests.swift`, `ApplyPlannerTests.swift`, and the new
  `Tests/IntakeKitTests/Intake/EstimateSchemaTests.swift`.

**Interfaces:**
- Produces:
  - `NewBead.estimateMinutes: Int?`, a new last init parameter with default `nil`.
  - `FieldSet.estimateMinutes: Int?`, a new last init parameter with default `nil`. `isEmpty`
    includes it.
  - `ChangeOp.followUp(tempId: String, of: String, title: String, description: String, pre: Precondition, estimateMinutes: Int?)`
  - JSON key `estimateMinutes` on every op.
  - `ValidationError.estimateOutOfRange(op:minutes:)`
  - `public static let estimateRange = 1...1440` on `ChangeSetValidator`.

- [ ] **Step 1: Write the failing tests**

```swift
// EstimateSchemaTests
func testTheOpSchemaCarriesEstimateMinutesOnEveryOp() {
    // Parse Triage.op as JSON. Assert that "estimateMinutes" is in "required" and that its
    // properties type is ["integer","null"]. Assert the same for the "set" object.
}
func testTheRulesAskForAnEstimate() {
    let rules = Triage.changeSetRulesText(observedAt: .init(timeIntervalSince1970: 0))
    XCTAssertTrue(rules.contains("estimateMinutes"))
    XCTAssertTrue(rules.contains("minutes one coding agent needs"))
}
// ChangeSetCodingTests
func testEstimateRoundTripsOnCreateFollowUpAndEdit()   // 25, 10, 40 survive encode→decode
func testAnOpWithoutEstimateDecodesAsNil()             // pre-change JSON literal → nil
func testANilEstimateIsNotEncoded()                    // encoded JSON has no "estimateMinutes" key
// ChangeSetValidatorTests
func testAnEstimateOutsideOneToFourteenFortyIsRefused() // 0 and 1441 → .estimateOutOfRange; 1 and 1440 pass
// ChangeSetPatchTests
func testAReplaceWithoutEstimateKeepsTheOldOne()
// ApplyPlannerTests
func testAFollowUpCarriesItsEstimateIntoTheCreateStep()
```

- [ ] **Step 2: Run the tests and confirm they fail.**
  Run: `FD_TEST_FILTER=EstimateSchemaTests,ChangeSetCodingTests,ChangeSetValidatorTests,ChangeSetPatchTests,ApplyPlannerTests ./scripts/test-logic.sh`
  Expected: compile errors or FAIL on the new tests.

- [ ] **Step 3: Implement the model, Codable, schema, rule, validator, patch and planner changes.**
  - **Rule text** (add to the first bullet list of `changeSetRulesText`):
    `- Set estimateMinutes on every createTask and followUp: the minutes one coding agent needs from claim to close, including tests and verification (1–1440). Use null on other ops.`
  - Add `estimateMinutes` to the `createTask` and `followUp` lines of the per-op list.

- [ ] **Step 4: Update every `.followUp` pattern** with one extra trailing `_` or binding.
  - **IntakeKit:**
    - `ChangeSetValidator.swift:63,124`
    - `PlanMetrics.swift:172`
    - `DriftClassifier.swift:25`
    - `Tasks/TaskSet.swift:148,167`
    - `ApplyPlanner.swift:21,48`
    - `RoundPrompts.swift:876`
    - `Tasks/ReviseScope.swift:110,128,138`
    - `Tasks/TaskSet+Review.swift:42`
    - `Tasks/ReviewAmendments.swift:85,221,249,255,283,289`
  - **FlightDeck:**
    - `Intake/IntakeService.swift:210,2717,2730,2749`
    - `Planning/TaskGraph/ReviewBarModel.swift:133,167`
  - **Tests:** about 53 sites (`rg -n '\.followUp\(' Tests`).
  - Run: `rg -n 'followUp\(' Sources Tests | rg -v estimateMinutes`. Check each hit compiles
    with 6 bindings.

- [ ] **Step 5: Regenerate the schema fixture.**
  - Write `Triage.schemaJSON` to `Tests/FlightDeckTests/Fixtures/Intake/triage-schema.json`, in
    the way `RoundPromptsTests.testTriageSchemaJSONUnchangedByTheRefactor` reads it.
  - Confirm the diff only adds `estimateMinutes` (in 2 `required` arrays and 2 `properties`
    objects).

- [ ] **Step 6: Run the tests and confirm they pass.**
  Run: `FD_TEST_FILTER=EstimateSchemaTests,ChangeSetCodingTests,ChangeSetValidatorTests,ChangeSetPatchTests,ApplyPlannerTests,RoundPromptsTests,ChangeSetKindTests,VisualRoundsTests,ArchRefsTests,AgentVocabularyGuardTests,TaskSetTests,ReviewAmendmentsTests,ReviseScopeTests ./scripts/test-logic.sh`
  Expected: all PASS.

- [ ] **Step 7: Commit:** `feat(flight-control): estimateMinutes on planned tasks`

---

### Task 2: Estimates on `BeadSnapshot` and `TaskSet.Node`, and editing them in review

**Files:**
- Modify: `Sources/IntakeKit/GraphSnapshot.swift`:
  - `BeadSnapshot` L3–16: add `estimatedMinutes: Int?` and `closeReason: String?`, both
    defaulting to nil in the init.
  - `ListEnvelope.Issue` L50–53: add `estimated_minutes` and `close_reason`.
  - Pass both through at L76–77.
- Modify: `Sources/IntakeKit/Tasks/TaskSet.swift`:
  - `Node` gets `public var estimateMinutes: Int? = nil`.
  - Fill it from the op at L158–179 (createBead, followUp, and the editBead `set` when it is
    non-nil).
  - For released and existing tasks, overlay it from the snapshot at L233–235, using
    `snapshot?.estimatedMinutes ?? node.estimateMinutes`.
  - `Field` gets `case estimate`.
- Modify: `Sources/IntakeKit/Tasks/ReviewAmendments.swift`:
  - `assign` L232–268: parse an Int and check `ChangeSetValidator.estimateRange`; out of range
    throws `.invalid(.estimateOutOfRange(...))`. It applies to createBead, followUp and
    editBead.
  - `carry` L271–302.
- Modify: `Sources/IntakeKit/Tasks/TaskSetDiff.swift:107-115`: add an "Estimate" line.
- Modify (app, exhaustive switches):
  - `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskInspector.swift`: `editableFields` L261
    (add `.estimate` for `.new`, `.followUp` and `.edit`), `value(_:of:)` L272 and `committed`
    L294;
  - `TaskEditActions.swift:45,214`;
  - `TaskFieldEditor.control`: a numeric `TextField` in minutes, placed next to the `.priority`
    case at L800.
- Test: `GraphSnapshotTests`, `TaskSetTests`, `ReviewAmendmentsTests`, `TaskSetDiffTests`
  (IntakeKit); `TaskInspectorTests` (app).

**Interfaces:**
- Consumes: Task 1's fields.
- Produces:
  - `BeadSnapshot.estimatedMinutes: Int?` and `BeadSnapshot.closeReason: String?`
  - `TaskSet.Node.estimateMinutes: Int?`
  - `TaskSet.Field.estimate` (raw value `"estimate"`). Review editing stores it in `reviewPatch`
    through the existing `set(_:to:at:)`.

- [ ] **Step 1: Write the failing tests.**
  - `GraphSnapshotTests.testListDecodesEstimateAndCloseReason`: a `br list` JSON line with
    `"estimated_minutes":30,"close_reason":"done"` gives 30 and "done". A line without them
    gives nil.
  - `TaskSetTests.testANodeCarriesItsPlannedEstimate`: a create with 25 gives
    `node.estimateMinutes == 25`.
  - `TaskSetTests.testALiveEstimateWinsOverThePlannedOne`: `live` snapshot 40 and plan 25 give 40.
  - `ReviewAmendmentsTests.testAReviewerCanEditAnEstimate`: `set(.estimate, to: "45", at: 0)`
    makes the amended op's `estimateMinutes` 45, and `editedFields` contains `.estimate`.
  - `ReviewAmendmentsTests.testAnEstimateEditOutsideTheRangeIsRefused`: "0", "1441" and "abc"
    throw.
  - `TaskSetDiffTests.testAChangedEstimateShowsInTheDiff`.
- [ ] **Step 2: Run and confirm they fail.**
  `FD_TEST_FILTER=GraphSnapshotTests,TaskSetTests,ReviewAmendmentsTests,TaskSetDiffTests ./scripts/test-logic.sh`
- [ ] **Step 3: Implement the changes in the files above.**
- [ ] **Step 4: Run the logic tests, then the app tests.**
  - `FD_TEST_FILTER=GraphSnapshotTests,TaskSetTests,ReviewAmendmentsTests,TaskSetDiffTests ./scripts/test-logic.sh`
  - `FD_TEST_FILTER=TaskInspectorTests,IntakeServiceReviewEditTests ./scripts/test-unit.sh`
  - Expected: PASS.
- [ ] **Step 5: Commit:** `feat(flight-control): task estimates on snapshots, task sets and review edits`

---

### Task 3: Write estimates to `br` on release, and record the plan's estimates

**Files:**
- Modify: `Sources/FlightDeck/Intake/BeadWriter.swift`:
  - `.create`: append `["-e", "\(m)"]` when `bead.estimateMinutes` is non-nil (L74–89).
  - `.update`: append `["--estimate", "\(m)"]` when `set.estimateMinutes` is non-nil (L115–120).
- Modify: `Sources/IntakeKit/ShadowGraph.swift:193-202,215-222`, the same two argv changes.
- Create: `Sources/IntakeKit/FlightControl/Swarm/EstimateHistory.swift`.
- Modify: the release path in `IntakeService`, the function that calls `BeadWriter.apply` and
  stores `ReleaseRecord.idMap`. After a successful apply, append one `EstimateChange` per
  created task that has an estimate:
  - `task` = its bead id from `idMap`;
  - `from: nil`;
  - `source` = `"review"` when the reviewer edited the estimate (`reviewEdited` contains
    `.estimate`), else `"plan"`.
  - Also append one per applied `.update` step whose `set.estimateMinutes` is non-nil (a later
    intake re-sizing an existing task): `source` = `"intake:<intake id>"`, `from` = the task's
    `graph.json` `estimatedMinutes`.
- Test:
  - `Tests/FlightDeckTests/Intake/BeadWriterTests.swift`
  - `Tests/FlightDeckTests/FlightControlL3/Routing/BeadWriterBlockTests.swift` (the L44 argv
    stays unchanged with no estimate)
  - `Tests/IntakeKitTests/Intake/ShadowGraphTests.swift`
  - new `Tests/IntakeKitTests/FlightControlL3/Swarm/EstimateHistoryTests.swift`

**Interfaces:**
- Produces:

```swift
public struct EstimateChange: Codable, Equatable, Sendable {
    public var task: String          // the bead id
    public var from: Int?
    public var to: Int
    public var source: String        // "plan" | "review" | "intake:<uuid>" | "reestimate:<wave>"
    public var reason: String?
    public var at: Date
}
public struct EstimateHistory: Sendable {
    public init(intakeDirectory: URL)  // file: <dir>/estimate-history.jsonl
    public func append(_ changes: [EstimateChange]) throws   // LockedAppend.withLockedFile
    public func read() -> [EstimateChange]                    // undecodable lines are skipped
    /// The latest `to` at or before `date` for `task`.
    public static func estimate(of task: String, at date: Date, in changes: [EstimateChange]) -> Int?
}
```

- [ ] **Step 1: Write the failing tests.**
  - `BeadWriterTests.testACreateWithAnEstimatePassesDashE`: argv contains `"-e","25"`.
  - `BeadWriterTests.testAnUpdateWithAnEstimatePassesEstimate`: argv contains `"--estimate","40"`.
  - `ShadowGraphTests.testShadowCreateCarriesTheEstimate`.
  - `EstimateHistoryTests.testAppendThenReadRoundTrips`.
  - `EstimateHistoryTests.testEstimateAtADateIsTheLatestChangeBeforeIt`: changes at t0 → 20 and
    t2 → 35. Then `at: t1` gives 20, `at: t3` gives 35, and `at:` before t0 gives nil.
  - `EstimateHistoryTests.testAGarbageLineIsSkipped`.
- [ ] **Step 2: Run and confirm they fail.**
  - `FD_TEST_FILTER=ShadowGraphTests,EstimateHistoryTests ./scripts/test-logic.sh`
  - `FD_TEST_FILTER=BeadWriterTests,BeadWriterBlockTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement.** Use the ISO-8601 date strategy, as `SwarmStore` does.
- [ ] **Step 4: Run both commands again.** Expected: PASS.
  - Also check against the real tool once: `br create --help | rg -- '--estimate'` must print
    the flag.
- [ ] **Step 5: Commit:** `feat(flight-control): release writes task estimates to the tracker`

---

### Task 4: `ETAFormat`, the shared text

**Files:**
- Create: `Sources/FleetKit/ETAFormat.swift`. FleetKit is linked by the Mac app and, as
  FleetKitiOS, by the phone.
- Test: `Tests/FleetKitTests/ETAFormatTests.swift`.

**Interfaces:**
- Produces:

```swift
public enum ETAFormat {
    /// "~25m", "~1h", "~2h 45m". Rounds to 5 under 60, to 15 at 60 and above; never below "~5m".
    public static func duration(_ minutes: Double) -> String
    public struct Badge: Equatable, Sendable { public var text: String; public var overrun: Bool }
    /// Queued: "~25m" (fallback estimate: "~?"). Running: "18m / ~25m" (elapsed floored to
    /// whole minutes, unrounded). Done: "32m (est ~25m)", or "32m" with no estimate.
    public static func badge(estimate: Int?, isFallback: Bool, elapsed: Double?, actual: Double?) -> Badge
    /// "Wave 2 · ~40m"; `span` nil → "Wave 2". `wave` is 1-based.
    public static func waveLabel(_ wave: Int, span: Double?) -> String
    /// "4:40 PM" in the given locale and time zone (DateFormatter, timeStyle .short).
    public static func clock(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String
    /// The released-bar and phone-card line, as in spec §9.1.
    public static func progressLine(remaining: Double, etaAt: Date?, paused: Bool,
                                    reestimatedAfterWave: Int?, reestimating: Bool,
                                    waitingOutside: Int, locale: Locale = .current,
                                    timeZone: TimeZone = .current) -> String
    /// "~2h 45m at 3 agents"
    public static func reviewLine(minutes: Double, cap: Int) -> String
}
```

- [ ] **Step 1: Write the failing tests** with exact strings. Use `en_US_POSIX` and UTC for the
  clock.

```swift
XCTAssertEqual(ETAFormat.duration(23), "~25m")
XCTAssertEqual(ETAFormat.duration(2), "~5m")
XCTAssertEqual(ETAFormat.duration(62), "~1h")
XCTAssertEqual(ETAFormat.duration(160), "~2h 45m")
XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: nil, actual: nil), .init(text: "~25m", overrun: false))
XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: true, elapsed: nil, actual: nil).text, "~?")
XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: 18.7, actual: nil), .init(text: "18m / ~25m", overrun: false))
XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: 31, actual: nil).overrun, true)
XCTAssertEqual(ETAFormat.badge(estimate: 25, isFallback: false, elapsed: nil, actual: 32).text, "32m (est ~25m)")
XCTAssertEqual(ETAFormat.waveLabel(2, span: 38), "Wave 2 · ~40m")
// At 16:40 UTC:
XCTAssertEqual(ETAFormat.progressLine(remaining: 110, etaAt: t1640, paused: false, reestimatedAfterWave: 2, reestimating: false, waitingOutside: 0, ...),
               "~1h 45m left · done ≈ 4:40 PM · re-estimated after wave 2")
XCTAssertEqual(ETAFormat.progressLine(remaining: 110, etaAt: nil, paused: true, ...), "~1h 45m of work left · paused")
XCTAssertEqual(ETAFormat.progressLine(remaining: 110, etaAt: t1640, paused: false, reestimatedAfterWave: nil, reestimating: true, ...),
               "~1h 45m left · done ≈ 4:40 PM · re-estimating…")
XCTAssertEqual(ETAFormat.progressLine(remaining: 30, etaAt: t, paused: false, reestimatedAfterWave: nil, reestimating: false, waitingOutside: 2, ...),
               "at least ~30m left · done ≈ 4:40 PM · waiting on 2 outside tasks")
XCTAssertEqual(ETAFormat.reviewLine(minutes: 160, cap: 3), "~2h 45m at 3 agents")
```

- [ ] **Step 2: Run and confirm it fails:** `FD_TEST_FILTER=ETAFormatTests ./scripts/test-logic.sh`
- [ ] **Step 3: Implement `ETAFormat`.**
- [ ] **Step 4: Run and confirm it passes.**
- [ ] **Step 5: Commit:** `feat(fleet): ETA text formatter shared by Mac and phone`

---

### Task 5: `ProjectETA`, the simulation

**Files:**
- Create: `Sources/IntakeKit/Tasks/ProjectETA.swift`.
- Test: `Tests/IntakeKitTests/Tasks/ProjectETATests.swift`.

**Interfaces:**
- Consumes:
  - `TaskSet.Node.estimateMinutes`, `.status`, `.releasedID` and `.taskKind` (Task 2);
  - `TaskActuals` (Task 6) only through the `elapsed` closure below, so this task does not
    depend on Task 6.
- Produces:

```swift
public struct ETAInput: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case done
        case running(remaining: Double)
        case queued(work: Double)
        case outside(finish: Double?)   // nil = open with no estimate → treated as 0, counted
    }
    public struct Task: Equatable, Sendable {
        public var id: String; public var dependsOn: [String]; public var state: State; public var isFallback: Bool
    }
    public var tasks: [Task]
    public var cap: Int
    public var order: [String]   // dispatch order of queued tasks; missing ids follow in `tasks` order
}
public struct ETAResult: Equatable, Sendable {
    public var makespan: Double              // minutes from now
    public var floor: Double                 // critical path, ignoring the cap
    public var start: [String: Double]; public var finish: [String: Double]
    public var waveSpans: [Int: Double]      // TaskSet wave → last finish − first start
    public var waitingOutside: Int
    public var unestimated: Int
}
public enum ProjectETA {
    public static func simulate(_ input: ETAInput, waves: [String: Int] = [:]) -> ETAResult
    /// nil when no swarm task has an estimate.
    public static func input(set: TaskSet, released: Bool, cap: Int, ranking: [String],
                             overhead: Double, elapsed: (String) -> Double?) -> ETAInput?
    public static func effectiveCap(cap: Int, poolCaps: [String: Int]) -> Int  // max(1, min(cap, Σ poolCaps)) ; empty poolCaps → cap
}
```

**`input(set:...)` rules (spec §6):**
- **Swarm tasks:** non-dropped nodes whose origin is `.new` or `.followUp`. When `released`, only
  those with a `releasedID`. The lookup key for `ranking` and `elapsed` is
  `node.releasedID ?? node.id`.
- **Missing estimates:** use the median `estimateMinutes` of swarm tasks with the same
  `taskKind`, else the median over all swarm tasks, and set `isFallback = true`. Use the lower
  median for an even count. If no swarm task has an estimate, return `nil`.
- **State:**
  - status `.done` or `.deferred` → `.done`;
  - `.inProgress` → `.running(remaining: max(est − elapsed, 0.1·est, 1))`, where a nil elapsed
    counts as 0;
  - otherwise → `.queued(work: est + overhead)`.
- **Outside blockers:** every non-swarm node upstream of a swarm task, through `blocks` edges
  (use `set.upstream(of:)`). Done → `.done`. Open with `estimateMinutes` → `.outside(finish: est)`.
  Open with none → `.outside(finish: nil)`.
- **Order:** the ids in `ranking` first, in that order. Then the rest by priority ascending,
  then by `set.nodes` order (plan order stands in for `created_at`).

**`simulate` algorithm** (event-driven list scheduling; deterministic):

```
t = 0; running = {running tasks: finish = remaining}; outside finish = finish ?? 0; done = {done}
loop:
  ready = queued tasks whose every dep is done-or-finished-by-t, in `order`
  while running.count < cap and ready non-empty: start next at t, finish = t + work
  if nothing running and no outside pending and queued remain and ready empty:   // deadlock (cycle, never-closing dep)
      start the first remaining queued task in `order` at t regardless of deps
  t = min finish among running ∪ pending outside; mark all finishing at t done
until no queued or running remain
makespan = max finish (0 if none); floor = longest dependsOn chain of remaining time, no cap
```

- [ ] **Step 1: Write the failing tests** (the numbers are exact):

```swift
func testTheWaveSumOverestimatesWhenTheCapIsHigh() {
    // A(10) and B(60) in wave 1; C(10) depends only on A; cap 3 → makespan 60 (wave sum would say 70)
}
func testAWaveWiderThanTheCapSerializes() {
    // 6 independent 10-min tasks, cap 3 → makespan 20; floor 10
}
func testRunningTasksHoldSlotsFromTimeZero()        // running(5) + queued 10,10 at cap 2 → 15
func testAnOverrunningTaskKeepsAFloorOfWork()       // est 20, elapsed 50 → remaining 2 (10% of 20); est 5, elapsed 50 → 1
func testAnOutsideBlockerWithoutAnEstimateIsCountedAndTreatedAsDone() // waitingOutside == 1, makespan = own work
func testAnOutsideBlockerWithAnEstimateDelaysItsDependents()          // outside 30 → dependent 10 → 40; uses no slot
func testOrderFollowsTheRankingThenPriority()       // cap 1: ranking ["b"], then priority → start order b, a(P1), c(P2)
func testAMissingEstimateUsesTheKindMedianThenTheSetMedian() // isFallback true; unestimated == 1
func testNoEstimatesGivesNoETA()                    // input(...) == nil
func testADeadlockReleasesTheFirstRemainingTaskInOrder() // a⇄b cycle, cap 1 → terminates, makespan = a + b
func testWaveSpansAreFirstStartToLastFinish()       // wave 1: 0…60 → waveSpans[0] == 60
func testEffectiveCapIsAtLeastOne()                 // effectiveCap(cap: 3, poolCaps: ["local": 0]) == 1; ([:]) == 3; (["a":1,"b":1]) == 2
func testDeterministic()                            // same input twice → equal results
```

- [ ] **Step 2: Run and confirm they fail:** `FD_TEST_FILTER=ProjectETATests ./scripts/test-logic.sh`
- [ ] **Step 3: Implement `ProjectETA`.**
- [ ] **Step 4: Run and confirm they pass.**
- [ ] **Step 5: Measure performance.**
  - Add `testPerfOn150Tasks` with `measure {}`, using a generated 150-task, 300-edge set at cap 3.
  - Record the average from the test output in the commit message. It must be under 5 ms.
- [ ] **Step 6: Commit:** `feat(flight-control): project ETA by simulating the capped swarm (<N> ms @150 tasks)`

---

### Task 6: `TaskActuals` and `EstimateCalibration`

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Swarm/TaskActuals.swift` and
  `EstimateCalibration.swift`.
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/TaskActualsTests.swift` and
  `EstimateCalibrationTests.swift`.

**Interfaces:**
- Consumes: `SwarmLogEntry` (`Sources/IntakeKit/FlightControl/Swarm/SwarmRecord.swift:192`) and
  `EstimateChange` (Task 3).
- Produces:

```swift
public struct TaskActuals: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var closedMinutes: Double     // sum of finished attempts
        public var runningSince: Date?       // open attempt's claim time
        public var firstClaim: Date?
        public var isClosed: Bool            // last attempt ended in .close
    }
    public var byTask: [String: Entry]       // bead id
    public var overheadMinutes: Double?      // median claim→prompt over (task, session) pairs
    public static func build(_ logs: [[SwarmLogEntry]]) -> TaskActuals
    public func elapsed(_ task: String, now: Date) -> Double?   // closedMinutes + (now − runningSince)
    public func actual(_ task: String) -> Double?                // closedMinutes when isClosed
}
public struct EstimateCalibration: Codable, Equatable, Sendable {
    public struct Sample: Equatable, Sendable { public var kind: String?; public var estimate: Int; public var actual: Double }
    public var sampleCount: Int
    public var ratio: Double                 // median actual/estimate
    public var medianByKind: [String: Double]
    public static func from(_ samples: [Sample]) -> EstimateCalibration?   // nil when < 5
    public var promptBlock: String           // "## Estimate calibration" section, see Step 3
}
```

**Attempt rules (spec §7.3):**
- `.claim` opens an attempt.
- `.close` closes it, and `isClosed` becomes true.
- `.reopen`, `.stuck` and `.error` close it with `isClosed = false`, and the time counts.
- `.handoff` keeps the attempt open (its session changes).
- Logs are merged and sorted by `at`.
- A task with no `.claim` has no entry.

- [ ] **Step 1: Write the failing tests.**
  - `testClaimToCloseIsTheActual`: claim at t0 and close at t0+32 min → `actual == 32`.
  - `testAReopenStartsANewAttemptAndActualsSum`: 10 + reopen, then 15 + close → 25.
  - `testAHandoffDoesNotSplitTheAttempt`.
  - `testAnAttemptSpansAnAppRestart`: claim in log A, close in log B 3 h later → 180.
  - `testElapsedOfARunningTask`: `elapsed(now: claim + 18 min) == 18`, and `actual == nil`.
  - `testOverheadIsTheMedianClaimToPrompt`.
  - `testACloseWithoutAClaimHasNoEntry`.
  - `testCalibrationNeedsFiveSamples`: 4 samples → nil.
  - `testCalibrationRatioAndKindMedians`: estimates 10/20/30/40/50 with actuals 15/30/45/60/75
    → ratio 1.5, and `medianByKind["feature"]` exact.
  - `testThePromptBlockNamesTheRatio`: contains "1.5×" and each kind's median, through
    `ETAFormat`-free plain minutes.
- [ ] **Step 2: Run and confirm they fail:** `FD_TEST_FILTER=TaskActualsTests,EstimateCalibrationTests ./scripts/test-logic.sh`
- [ ] **Step 3: Implement.**
  - The `promptBlock` text:
    `## Estimate calibration\nIn this project, tasks took <ratio>× their estimates (median of <n> tasks).\nMedian actual minutes by kind: <kind>: <m>, …\nAdjust your estimates for this.`
  - Round the ratio to 1 decimal and the minutes to whole numbers.
- [ ] **Step 4: Run and confirm they pass.**
- [ ] **Step 5: Commit:** `feat(flight-control): task actuals from swarm logs, and estimate calibration`

---

### Task 7: Calibration in the planning prompts

Run this after Task 8: it reads `Intake.swarmIDs`.

**Files:**
- Modify: `Sources/IntakeKit/RoundPrompts.swift`:
  - `RoundContext` L263–305: add `public var calibration: EstimateCalibration? = nil`.
  - Add `static func calibrationBlock(_ c: RoundContext) -> String`, which returns `""` when nil
    and is shaped like `visualsCatalogue` at L688.
  - Append it after `steering(c)` at L679, 782, 802, 818 and 867.
- Modify: `Sources/IntakeKit/RoundExecutor.swift`, `context(_:graphFile:observedAt:)` L1036–1052.
  Set `ctx.calibration` by decoding `<intake dir>/calibration.json` through the `TapeStore`'s
  intake directory. Leave it nil when the file is missing or unreadable.
- Create: `Sources/FlightDeck/Intake/IntakeService+ETA.swift`, with
  `func calibration(project: String) -> EstimateCalibration?` (Interfaces).
- Modify: `IntakeService`, the function that starts the detached round runner (where
  `IntakeRunner` is launched for a round). Right before the launch, write
  `calibration(project:)` to `<store.directory(for: id)>/calibration.json`. When the result is
  nil, remove the file.
- Test: `Tests/IntakeKitTests/Intake/RoundPromptsTests.swift`, `RoundExecutorTests.swift`, and
  the new `Tests/FlightDeckTests/Intake/IntakeServiceCalibrationTests.swift`.

**Interfaces:**
- Consumes: `EstimateCalibration`, `TaskActuals` (Task 6); `EstimateHistory` (Task 3).
- Produces:
  - `IntakeService.calibration(project: String) -> EstimateCalibration?`
  - **Samples** come from every released intake of the project that has `swarmIDs` (Task 8).
  - For each created task: `kind` is the TaskSet node's `taskKind`; `estimate` is
    `EstimateHistory.estimate(of: beadID, at: firstClaim)`; `actual` is
    `TaskActuals.actual(beadID)`.
  - The logs are read with `SwarmStore.log(swarm:)` for each id.

- [ ] **Step 1: Write the failing tests.**
  - `RoundPromptsTests.testEncodeCarriesTheCalibrationBlockWhenThereIsOne`, plus the same check
    for polish.
  - `RoundPromptsTests.testNoCalibrationAddsNothing`: the prompt with nil equals today's prompt
    byte for byte.
  - `RoundExecutorTests.testContextReadsCalibrationJSON`.
  - `IntakeServiceCalibrationTests.testCalibrationJoinsHistoryAndActualsAcrossIntakes`: two
    intakes with 3 samples each → `sampleCount == 6`.
- [ ] **Step 2: Run and confirm they fail.**
  - `FD_TEST_FILTER=RoundPromptsTests,RoundExecutorTests ./scripts/test-logic.sh`
  - `FD_TEST_FILTER=IntakeServiceCalibrationTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run both and confirm they pass.**
- [ ] **Step 5: Commit:** `feat(flight-control): planning rounds see this project's estimate calibration`

---

### Task 8: Swarm plumbing: swarm ids on the intake, the ranking, `.reestimate` and `setEstimate`

**Files:**
- Modify: `Sources/IntakeKit/Intake.swift` (hand-written Codable: CodingKeys L193, decode L200,
  encode L240; designated init L161). Add:
  - `public var swarmIDs: [UUID]`, decoded `?? []` and encoded only when non-empty;
  - `public var reestimatedWaves: Set<Int>`, decoded from `[Int]` `?? []` and encoded as a
    sorted array only when non-empty (the `confirmedDrift` pattern).
- Modify: `Sources/IntakeKit/FlightControl/Swarm/SwarmRecord.swift`:
  - `SwarmRecord.ranking: [String] = []`, decoded `?? []`. If the synthesized Codable cannot
    give a default, add a `decodeIfPresent` init.
  - `SwarmLogEntry.Kind.reestimate`.
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift`, `fillSlots()` L136–178.
  Store `record.ranking = ready.map(\.id)` (the scheduler-sorted list) before filtering. Call
  `changed()` only when it differs.
- Modify: `SwarmBackend.swift`. Add `func setEstimate(_ id: String, minutes: Int, project: String) async -> Bool`
  to the protocol, implemented on `BrSwarmBackend` as `["update", id, "--estimate", "\(minutes)"]`
  (`writeBlock` L80 is the template). Also add it to `FakeSwarmBackend` (`SwarmTestSupport.swift:16`),
  recording the calls in `estimates: [(String, Int)]`.
- Modify: `SwarmService.launch` (L129) callers. In `ProjectView.swift:221`, where an `.intake`
  filter is launched, call the new `IntakeService.noteSwarmLaunched(_ intakeID: UUID, swarm: UUID)`.
  It appends to `swarmIDs` and saves.
- Test:
  - `Tests/IntakeKitTests/Intake/IntakeStoreTests.swift`
  - `Tests/IntakeKitTests/FlightControlL3/Swarm/SwarmRecordTests.swift`
  - `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmControllerFillTests.swift`
  - `BrSwarmBackendTests.swift`

**Interfaces:**
- Produces: `Intake.swarmIDs`, `Intake.reestimatedWaves`, `SwarmRecord.ranking`,
  `SwarmLogEntry.Kind.reestimate`, `SwarmBackend.setEstimate(_:minutes:project:)` and
  `IntakeService.noteSwarmLaunched(_:swarm:)`.

- [ ] **Step 1: Write the failing tests.**
  - `IntakeStoreTests.testSwarmIDsAndReestimatedWavesRoundTripAndOldFilesDecode`.
  - `SwarmRecordTests.testAnOldRecordDecodesWithAnEmptyRanking`.
  - `SwarmControllerFillTests.testFillKeepsTheSchedulerRanking`: a ready list in the order
    b, a → `record.ranking == ["b","a"]`.
  - `BrSwarmBackendTests.testSetEstimateRunsUpdate`: argv is
    `["update","t-1","--estimate","30"]`.
- [ ] **Step 2: Run and confirm they fail.**
  - `FD_TEST_FILTER=IntakeStoreTests,SwarmRecordTests ./scripts/test-logic.sh`
  - `FD_TEST_FILTER=SwarmControllerFillTests,BrSwarmBackendTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run both and confirm they pass.** Also run the whole Swarm suite:
  `FD_TEST_FILTER=SwarmControllerCompletionTests,SwarmControllerFillTests,SwarmServiceTests,SwarmStoreTests ./scripts/test-unit.sh`
- [ ] **Step 5: Commit:** `feat(flight-control): intakes remember their swarms; swarm keeps its ranking`

---

### Task 9: `WaveProgress`, and the released `TaskSet` built in the service

**Files:**
- Create: `Sources/IntakeKit/Tasks/WaveProgress.swift`.
- Modify: `Sources/FlightDeck/Intake/IntakeService+ETA.swift`. Add
  `func releasedTaskSet(_ id: UUID, live: [String: BeadSnapshot]) -> TaskSet?` and
  `func releasedWatchIDs(_ id: UUID) -> Set<String>`. Lift both out of
  `IntakeDetailView.refreshReviewTasks()` (L503) and `watchedIDs` (L492–499), with no change in
  behaviour: `TaskSet.review(...)`, then `markingAgentBlocked`, then `markingRevised`.
- Modify: `Sources/FlightDeck/Intake/IntakeDetailView.swift` so it calls the two lifted
  functions.
- Test: `Tests/IntakeKitTests/Tasks/WaveProgressTests.swift`; the existing
  `IntakeDetailViewRenderTests` and `ReleasedTaskWatcherTests` must still pass.

**Interfaces:**
- Produces:

```swift
public struct WaveProgress: Equatable, Sendable {
    public var waves: [Int]              // distinct TaskSet waves of swarm tasks, ascending
    public var completed: Set<Int>       // every swarm task in it .done or .deferred
    public var unfinished: Int           // swarm tasks not done/deferred
    public var current: Int?             // lowest wave in `waves` not completed
    public var displayIndex: Int?        // 1-based position of `current` in `waves`
    public static func of(_ set: TaskSet) -> WaveProgress   // swarm tasks = released created nodes (ProjectETA's rule)
    /// Waves to fire now: completed − already, empty when unfinished == 0.
    public func newlyCompleted(since already: Set<Int>) -> Set<Int>
}
```

- [ ] **Step 1: Write the failing tests.**
  - `testWavesCompleteOutOfOrder`: wave 2 all done while wave 1 still has one in progress →
    `completed == [2]` and `current == 1`.
  - `testDeferredCountsAsComplete`.
  - `testOutsideTasksDoNotDefineWaves`: an `.existing` blocker in wave 0 → `waves` starts at 1,
    and `displayIndex == 1`.
  - `testNothingFiresOnceNothingIsLeft`: everything done → `newlyCompleted` is empty.
  - `testAWaveThatReopensIsNotCompleteButStaysRecorded`: completed `{1}`, a task reopens →
    `completed == []`, and `newlyCompleted(since: [1])` is empty.
- [ ] **Step 2: Run and confirm they fail:** `FD_TEST_FILTER=WaveProgressTests ./scripts/test-logic.sh`
- [ ] **Step 3: Implement `WaveProgress`, then lift the two service functions.**
- [ ] **Step 4: Run the tests.**
  - `FD_TEST_FILTER=WaveProgressTests ./scripts/test-logic.sh`
  - `FD_TEST_FILTER=ReleasedTaskWatcherTests,TaskInspectorTests ./scripts/test-unit.sh`
  - Expected: PASS.
- [ ] **Step 5: Commit:** `feat(flight-control): wave progress; the service builds the released task set`

---

### Task 10: The re-estimate prompt, schema, validator, and the estimator run

**Files:**
- Create: `Sources/IntakeKit/Reestimate.swift`.
- Create: `Sources/FlightDeck/Intake/IntakeService+Reestimate.swift`.
- Test: `Tests/IntakeKitTests/Intake/ReestimateTests.swift` and
  `Tests/FlightDeckTests/Intake/IntakeServiceReestimateTests.swift`.

**Interfaces:**
- Consumes: Tasks 3, 6, 8 and 9. The app-side single-turn headless pattern is
  `IntakeService.turnResult` (`IntakeService.swift:2945`), using `HeadlessRequest` /
  `HeadlessCommand.build` / `headless.run` / `HeadlessOutput.parse`, with `resumeSessionID` for
  the repair turn. The account comes from `accountResolver.acquire(choice, agent:)`
  (`PlanningAccounts.swift:108`).
- Produces:

```swift
public enum Reestimate {
    public struct Estimate: Codable, Equatable, Sendable { public var id: String; public var minutes: Int; public var reason: String }
    public struct Output: Codable, Equatable, Sendable { public var estimates: [Estimate] }
    public static let schemaJSON: String   // strict: {"estimates":[{"id","minutes","reason"}]}, all required
    public struct TaskFacts: Equatable, Sendable {
        public var id: String; public var title: String; public var description: String?; public var acceptance: String?
        public var kind: String?; public var wave: Int; public var status: String
        public var original: Int?; public var current: Int?; public var history: [EstimateChange]
        public var actual: Double?; public var estimateAtClaim: Int?; public var closeReason: String?
        public var files: [String]; public var elapsed: Double?; public var holder: String?
    }
    public static func prompt(plan: String, wave: Int, tasks: [TaskFacts],
                              calibration: EstimateCalibration?, swarmRatio: Double?) -> String
    public enum Problem: Error, Equatable { case unknownTask(String), outOfRange(String, Int), duplicate(String)
        public var message: String }
    /// `open` = ids of tasks not done when the run started.
    public static func validate(_ output: Output, open: Set<String>) -> Result<[Estimate], Problem>
    public static func correction(_ problem: Problem) -> String
}

extension IntakeService {
    enum ReestimateOutcome: Equatable { case applied(changed: Int), deferred(String), failed(String) }
    /// Runs one estimator turn (plus at most one repair turn), then applies the result.
    /// `isOpen` reads the coordinator's latest live status when the answer arrives.
    func reestimate(_ id: UUID, wave: Int, set: TaskSet, actuals: TaskActuals, now: Date,
                    backend: SwarmBackend, isOpen: @MainActor (String) -> Bool,
                    log: @MainActor (SwarmLogEntry) -> Void) async -> ReestimateOutcome
}
```

**Run rules (spec §8.2–8.4):**
- **Seat:** `intake.roundConfig?.encoder` (agent, model, effort, account), with
  `access: .readOnly`, `cwd` = the project. If the intake has no encoder config, return
  `.deferred("no estimator seat")`.
- **Account:** if `acquire` fails, or the resolved account carries an over-limit notice and no
  lease, return `.deferred("no capacity")`. The coordinator retries on its next event. Always
  release the lease.
- **`files`:** Flight Deck runs `git log --all --name-only --format= --grep=<beadID>` in the
  project through `processRunner`. It keeps unique paths, at most 30. The seat cannot run git.
- **`plan`:** the intake's final plan text, the same source the Tasks | Plan toggle shows.
- **`swarmRatio`:** the median actual / `estimateAtClaim` over this intake's closed tasks, or
  nil when there are fewer than 2.
- **Apply:** for each validated estimate whose minutes differ from the current one:
  1. `backend.setEstimate`;
  2. collect an `EstimateChange(source: "reestimate:\(wave + 1)", reason: estimate.reason)`;
  3. skip any estimate whose task `isOpen` reports closed: it closed during the run.
  - Then write `EstimateHistory.append` once, and `log(SwarmLogEntry(kind: .reestimate, detail: "wave \(wave + 1): \(n) changed"))`.
- **Second rejection:** log `.error` with `"re-estimate: " + problem.message` and return
  `.failed`.

- [ ] **Step 1: Write the failing tests.**
  - **`ReestimateTests`:**
    - `testTheSchemaIsStrict`: all keys are required, and there are no additional properties.
    - `testThePromptListsOpenTasksActualsAndCalibration`: it contains each open id, "took 32 min
      (estimate 25)", the calibration block, and the words "total minutes" for in-progress
      tasks.
    - `testValidateRefusesUnknownDuplicateAndOutOfRange`: one case each, plus a valid case.
  - **`IntakeServiceReestimateTests`** (use a fake `HeadlessRunner` and `FakeSwarmBackend`):
    - `testAValidAnswerWritesChangedEstimatesHistoryAndOneLogEntry`: `backend.estimates` only
      holds the changed tasks, history gains the same count, and one `.reestimate` entry is
      logged.
    - `testABadAnswerGetsOneRepairTurnOnTheSameSession`: the second request has
      `resumeSessionID` set.
    - `testTwoBadAnswersKeepTheOldEstimates`: no `setEstimate` calls, `.error` is logged, and
      the result is `.failed`.
    - `testNoEncoderSeatDefers`.
- [ ] **Step 2: Run and confirm they fail.**
  - `FD_TEST_FILTER=ReestimateTests ./scripts/test-logic.sh`
  - `FD_TEST_FILTER=IntakeServiceReestimateTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement both files.**
- [ ] **Step 4: Run both and confirm they pass.** Also run
  `FD_TEST_FILTER=TerminologyGuardTests ./scripts/test-unit.sh`: the prompt is agent-facing, but
  the Problem `message` text may reach the UI.
- [ ] **Step 5: Commit:** `feat(flight-control): estimator seat re-estimates open tasks`

---

### Task 11: `ETACoordinator`, the live wave trigger and ETA snapshots

**Files:**
- Create: `Sources/FlightDeck/FlightControl/ETA/ETASnapshot.swift` and `ETACoordinator.swift`.
- Modify: `Sources/FlightDeck/SessionStore.swift`. Construct the coordinator next to
  `useSwarmService` (L2846) with closures, the same way `reservationsLookup` and `sendText` are
  wired. Call `coordinator.sync(records:)` from the swarm service's `onChange` (L2856).
- Test: `Tests/FlightDeckTests/FlightControlL3/ETA/ETACoordinatorTests.swift`.

**Interfaces:**
- Consumes:
  - `ReleasedTaskWatcher(project:ids:clock:now:read:)` (`ReleasedTaskWatcher.swift:53`), one per
    live intake swarm. The coordinator owns these, so the check does not depend on a view being
    on screen.
  - `IntakeService.releasedTaskSet` and `releasedWatchIDs` (Task 9), `WaveProgress` (Task 9),
    `ProjectETA` (Task 5), `TaskActuals` (Task 6), `IntakeService.reestimate` (Task 10), and
    `SwarmStore.log(swarm:)`.
- Produces:

```swift
struct ETASnapshot: Equatable {
    var result: ETAResult
    var computedAt: Date
    var etaAt: Date?                 // nil while paused
    var paused: Bool
    var progress: WaveProgress
    var reestimatedAfterWave: Int?   // 1-based display, highest fired
    var reestimating: Bool
    var actuals: TaskActuals
    var set: TaskSet
    var tag: String                  // stable hash of task statuses + estimates + reestimatedAfterWave + reestimating; changes only on spec §5 events
    func badge(_ node: TaskSet.Node, now: Date) -> ETAFormat.Badge?
}
@MainActor final class ETACoordinator: ObservableObject {
    struct Deps {
        var intake: (UUID) -> Intake?
        var taskSet: (UUID, [String: BeadSnapshot]) -> TaskSet?
        var watchIDs: (UUID) -> Set<String>
        var watcher: (String, Set<String>) -> ReleasedTaskWatcher
        var logs: ([UUID]) -> [[SwarmLogEntry]]
        var reestimate: (UUID, Int, TaskSet, TaskActuals, @MainActor (String) -> Bool) async -> IntakeService.ReestimateOutcome
        var markReestimated: (UUID, Set<Int>) -> Void   // persists Intake.reestimatedWaves
        var now: () -> Date
    }
    @Published private(set) var snapshots: [UUID: ETASnapshot]   // by intake id
    init(deps: Deps)
    func sync(records: [SwarmRecord])   // watch every .intake swarm in running/paused/draining; drop the rest
}
```

**Behaviour (spec §8.1):**
- **On each live change** for an intake:
  1. Build the `TaskSet`, the actuals (from `logs(intake.swarmIDs)`) and the `WaveProgress`.
  2. Build the ETA input with `cap = ProjectETA.effectiveCap(record.cap, record.poolCaps)`,
     `ranking = record.ranking` and `overhead = actuals.overheadMinutes ?? 1`.
  3. Store the snapshot. `etaAt = computedAt + makespan` unless `record.state == .paused`.
- **Firing a re-estimate:** take `newlyCompleted(since: intake.reestimatedWaves)`. If it is
  non-empty:
  1. Call `markReestimated` with the union **before** running, so a relaunch never refires.
  2. Run `reestimate` for the highest newly completed wave.
- **One at a time:** at most one run per intake. A request that arrives while one runs replaces
  the pending request. When the run finishes, the pending one (if any) runs next.
- **Deferred runs:** on `.deferred`, keep the wave as pending. Retry on the next live change or
  the next `sync`.
- **`reestimating`:** true from the start of a run to its end. Publish a new snapshot at both
  edges.

- [ ] **Step 1: Write the failing tests.** Use fake deps; drive the watcher through a stub
  `read`, as `ReleasedTaskWatcherTests` does.
  - `testALiveChangeProducesASnapshotWithAnETA`.
  - `testAPausedSwarmHasNoClockETA`.
  - `testCompletingAWaveRunsOneReestimateForIt`.
  - `testTwoWavesCompletingTogetherRunOnceForTheHigher`.
  - `testARequestDuringARunWaitsAndReplacesAnyPendingOne`: three completions, a slow first run
    → exactly 2 runs.
  - `testAWaveFiresOnceAcrossARelaunch`: a new coordinator, with the intake already carrying
    `reestimatedWaves = [1]` → no run for wave 1.
  - `testAnIntakeWithoutEstimatesNeverReestimates`: no snapshot, no run.
  - `testADeferredRunRetriesOnTheNextChange`.
  - `testAnAllReadySwarmIsIgnored`.
- [ ] **Step 2: Run and confirm they fail:** `FD_TEST_FILTER=ETACoordinatorTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement, and wire it in `SessionStore`.**
- [ ] **Step 4: Run and confirm they pass.** Also run
  `FD_TEST_FILTER=SwarmServiceTests,SwarmStoreWiringTests ./scripts/test-unit.sh`.
- [ ] **Step 5: Commit:** `feat(flight-control): ETA coordinator re-estimates after each wave`

---

### Task 12: Mac task views and inspector

**Files:**
- Modify: `Sources/FlightDeck/Intake/Planning/TaskGraph/TaskInspector.swift`:
  - Add `static func etaBadge(_ node: TaskSet.Node, snapshot: ETASnapshot?, review: ETAResult?, now: Date) -> ETAFormat.Badge?`.
    Before release it uses `node.estimateMinutes` (and `isFallback` from `review`); after
    release it uses `snapshot.badge`.
  - Add an "Estimate" section below the header. It shows the estimate (editable in review
    through Task 2's `.estimate` field), elapsed, actual, projected start and finish
    (`ETAFormat.clock` of `computedAt + start/finish`), and the history from `EstimateHistory`.
    Each history row reads `"<source label> · ~<to> · <reason>"`, where a source label of
    `reestimate:3` reads "after wave 3".
- Modify: `TaskGraphCanvas.swift`:
  - Append the ETA badge to `cardBadges` (L525) when present, orange when `overrun`.
  - The band label at L588 becomes `ETAFormat.waveLabel(band.wave + 1, span: spans[band.wave])`.
- Modify: `TaskBoardView.swift:71` and `TaskOutlineView.swift:59,62`, the same badge and the
  same wave label.
- Modify: `IntakeDetailView.swift`:
  - Pass `etaCoordinator.snapshots[intake.id]` (released) or a review `ETAResult` (review) down
    to `TaskViews` and `TaskInspector` (call site L1293).
  - The review `ETAResult` comes from the new
    `IntakeService.reviewETA(_ id: UUID, cap: Int = 3) -> ETAResult?`, which calls
    `ProjectETA.input(set: reviewTasks, released: false, cap:, ranking: [], overhead: 1, elapsed: { _ in nil })`.
- Test: `Tests/FlightDeckTests/Intake/Planning/TaskInspectorTests.swift`,
  `TaskGraphCanvasTests.swift`, and `TaskGraphRenderTests.swift` (new fixtures).

**Interfaces:**
- Consumes: `ETASnapshot` (Task 11), `ETAFormat` (Task 4) and `ProjectETA` (Task 5).
- Produces: `IntakeService.reviewETA(_:cap:)` and `TaskInspector.etaBadge(...)`.

- [ ] **Step 1: Write the failing tests.**
  - `TaskInspectorTests.testEtaBadgeBeforeRelease`: a node with 25 gives "~25m".
  - `TaskInspectorTests.testEtaBadgeRunningAndOverrun`.
  - `TaskInspectorTests.testHistoryRowLabelsReestimatesByWave`.
  - `TaskGraphCanvasTests.testCardBadgesIncludeTheEstimate`.
  - `TaskGraphCanvasTests.testBandLabelCarriesTheWaveSpan`.
- [ ] **Step 2: Run and confirm they fail:** `FD_TEST_FILTER=TaskInspectorTests,TaskGraphCanvasTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run them again,** plus the renders:
  `FD_PLANNING_RENDER_DIR=/private/tmp/claude-501/-Users-me-Projects-flight-deck/6063a358-b955-4a3c-b3b5-a7029893b0b2/scratchpad/renders FD_TEST_FILTER=TaskGraphRenderTests ./scripts/test-unit.sh`
  - Open the PNGs and check: badges on the cards, "Wave 2 · ~40m" on the bands, and the
    Estimate section in the inspector.
- [ ] **Step 5: Commit:** `feat(flight-control): ETA badges, wave spans and estimate history in the task views`

---

### Task 13: Mac bars, launch sheet and swarm chip

**Files:**
- Modify: `Sources/FlightDeck/Intake/Planning/TaskGraph/ReviewBar.swift:130`. Add an ETA item,
  `ETAFormat.reviewLine(minutes:cap: 3)`, joined with "·". Its popover shows:
  - "fastest possible: <duration(floor)>";
  - "<n> tasks without an estimate", when `unestimated > 0`;
  - "calibrated on <n> tasks (<ratio>×)", or "no history yet".
  - The model value goes on `ReviewBarModel` as `var etaLine: String?`.
- Modify: `ReleasedBar.swift` and `TaskGauge.swift:13`. Under the gauge, show
  `ETAFormat.progressLine(...)` from the snapshot, with accessibility id `task-eta-line`.
- Modify: `Sources/FlightDeck/FlightControl/Swarm/LaunchSheet.swift`:
  - `LaunchSheetModel` gains `var eta: ((Int) -> ETAResult?)?`, injected at `RootView.swift:103`
    as `{ cap in store.intakeService.reviewETA(intakeID, cap: cap) }` for `.intake` requests.
    For `.allReady` it is nil.
  - Next to the stepper (L279), show `Text(ETAFormat.duration(eta(cap).makespan))`, with
    accessibility id `launch-eta`. It updates with `cap`.
- Modify: `SwarmAnnotations.swift`:
  - `header(_:contested:)` (L57) gains `eta: ETASnapshot?`. When it is present, append
    `" · <duration(makespan)> left · wave <displayIndex> of <waves.count>"`.
  - `SwarmPopover` gains the `progressLine`.
  - `summary(forProject:)` (L83) looks the snapshot up through the intake id in
    `record.filter`.
- Test: `ReviewBarModelTests`, `LaunchSheetModelTests`, `SwarmAnnotationTests`, and the new
  `TaskGaugeTests`.

**Interfaces:**
- Consumes: Tasks 4, 5, 11 and 12 (`reviewETA`).

- [ ] **Step 1: Write the failing tests.**
  - `ReviewBarModelTests.testEtaLineAtTheDefaultCap`: "~2h 45m at 3 agents".
  - `LaunchSheetModelTests.testTheEtaFollowsTheCap`: with a stub `eta`, cap 1 and cap 6 give
    different strings.
  - `SwarmAnnotationTests.testHeaderShowsTimeLeftAndWave`: "… · ~1h 45m left · wave 2 of 4".
  - `TaskGaugeTests.testProgressLineWhilePaused`.
- [ ] **Step 2: Run and confirm they fail:** `FD_TEST_FILTER=ReviewBarModelTests,LaunchSheetModelTests,SwarmAnnotationTests,TaskGaugeTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run them, then `TerminologyGuardTests`.** Expected: PASS.
- [ ] **Step 5: Commit:** `feat(flight-control): project ETA in the review bar, launch sheet, released bar and swarm chip`

---

### Task 14: Phone wire

**Files:**
- Modify: `Sources/FleetKit/SwarmWireTypes.swift`. `WireSwarm` (L6) gains these optional fields,
  each `nil` by default in the init: `etaMinutes: Int?`, `etaAt: Date?`, `currentWave: Int?`,
  `waveCount: Int?`, `reestimatedAfterWave: Int?`, `reestimating: Bool?`, `waitingOutside: Int?`.
- Modify: `Sources/FleetKit/ReviewWire.swift`:
  - `WireReviewTask` (L57) gains `estimateMinutes: Int?`.
  - `WireReleaseReview` (L9) gains:
    - `projectETA: WireProjectETA?`;
    - `waveSpans: [WireWaveSpan]?`;
    - `releasedTasks: [WireReleasedTask]?`.
  - New types:
    - `WireProjectETA { minutes: Int; floorMinutes: Int; cap: Int; unestimated: Int; waitingOutside: Int }`
    - `WireWaveSpan { wave: Int; minutes: Int }`, where `wave` is 0-based, the same as
      `WireReviewTask.wave`.
    - `WireReleasedTask { id: String; title: String; shownID: String?; wave: Int; status: String; estimateMinutes: Int?; isFallback: Bool?; elapsedMinutes: Int?; actualMinutes: Int?; overrun: Bool? }`
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmWire.swift:10`. `wire(_:service:now:)`
  fills the new fields from the coordinator snapshot through the intake id in `record.filter`.
  `changes(from:to:)` already diffs, so pushes happen only when the snapshot changes.
- Modify: `Sources/FlightDeck/Intake/IntakeService+PhoneReview.swift`:
  - `wireTask` (L117) sets `estimateMinutes`.
  - The review path (L43–54) sets `projectETA` and `waveSpans` from `reviewETA(id)`.
  - `releasedReview` (L80–89) sets `releasedTasks`, `projectETA` and `waveSpans` from the
    coordinator snapshot.
- Modify: `IntakeDetailProjection.etag`. For `.released` and `.partiallyReleased`, fold in the
  coordinator snapshot's `tag`, so the phone re-pulls the released review on the spec §5
  events. The review is pulled, not pushed (`IntakeReviewModel.observe`).
- Test:
  - `Tests/FleetKitTests/ReviewWireCodingTests.swift`
  - `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmWireTests.swift`
  - `SwarmWireEmissionTests.swift`
  - `Tests/FlightDeckTests/IntakePhoneReviewTests.swift`

**Interfaces:**
- Consumes: `ETASnapshot` (Task 11) and `IntakeService.reviewETA` (Task 12).
- Produces: the wire fields above, which Task 15 relies on.

- [ ] **Step 1: Write the failing tests.**
  - `ReviewWireCodingTests.testEtaFieldsAreOptionalSoAnOlderMacStaysReadable`: copy the
    template at L77. Old JSON gives nil, and a new value round-trips.
  - `SwarmWireTests.testAnOlderSwarmDecodesWithoutEta`.
  - `SwarmWireEmissionTests.testAnEtaChangeEmitsOneProjectSwarm` and
    `testAClockTickAloneEmitsNothing`. Use the same snapshot with a later `now` → no event.
  - `IntakePhoneReviewTests.testAReleasedIntakeSendsItsTasksWithEstimates`.
  - `IntakePhoneReviewTests.testTheReleasedEtagMovesWhenTheEtaChanges`.
- [ ] **Step 2: Run and confirm they fail.**
  - `FD_TEST_FILTER=ReviewWireCodingTests ./scripts/test-logic.sh`
  - `FD_TEST_FILTER=SwarmWireTests,SwarmWireEmissionTests,IntakePhoneReviewTests ./scripts/test-unit.sh`
- [ ] **Step 3: Implement.** Encode `Date` the way the existing Wire `Date` fields are encoded.
- [ ] **Step 4: Run both and confirm they pass.**
- [ ] **Step 5: Commit:** `feat(phone): ETA fields on the swarm and review wire`

---

### Task 15: Phone UI

**Files:**
- Modify: `Sources/FlightDeckMobile/ReviewWaveMap.swift`:
  - `Item` (L13) gains `estimateMinutes: Int?`.
  - Add `func title(page:) -> String`. It becomes `"Wave n of N · ~40m"` when `waveSpans` has
    the page's wave; build it with `ETAFormat.waveLabel` plus " of N".
  - Add `var etaLine: String?`, which is `ETAFormat.reviewLine(minutes:cap:)` from `projectETA`.
- Modify: `ReviewWaveMapView.swift`:
  - The `header` (L86) shows `etaLine`.
  - `WaveMapPage.row` (L174) shows the "~25m" badge where the id is today. Keep the id in the
    open card's facts.
- Create: `Sources/FlightDeckMobile/ReleasedProgressModel.swift`. It builds the card from
  `WireReleaseReview` (released) and the project's `WireSwarm`:

```swift
struct ReleasedProgressModel: Equatable {
    struct Wave: Equatable { var wave: Int; var title: String; var tasks: [Row] }   // title: "Wave 2 · ~40m"
    struct Row: Equatable { var id: String; var title: String; var status: String; var badge: ETAFormat.Badge? }
    var line: String          // ETAFormat.progressLine(...) computed with remaining = etaAt − now (counts down locally)
    var waveLine: String?     // "wave 2 of 4"
    var waves: [Wave]
    init?(review: WireReleaseReview, swarm: WireSwarm?, now: Date)   // nil without releasedTasks
}
```

- Create: `Sources/FlightDeckMobile/ReleasedProgressCard.swift`. A read-only card: the line,
  the wave line, and a `DisclosureGroup` per wave with its rows. It uses a `TimelineView`
  `.periodic(from:by: 60)` so the line counts down without network traffic.
- Modify: `IntakeReviewSections.swift`, `statusSection` (L204). Show the card above the
  "Release" section when `ReleasedProgressModel` builds.
- Test: `Tests/FlightDeckMobileTests/ReviewWaveMapTests.swift`, the new
  `ReleasedProgressModelTests.swift`, and `IntakeRenderHarness.swift` (new fixtures based on
  `Fixture.released`, L1210).

**Interfaces:**
- Consumes: the Task 14 wire fields and `ETAFormat` (Task 4, from FleetKitiOS).

- [ ] **Step 1: Write the failing tests.**
  - `ReviewWaveMapTests.testTheTitleCarriesTheWaveSpan`.
  - `ReviewWaveMapTests.testTheEtaLineReadsAtTheCap`.
  - `ReleasedProgressModelTests.testWavesGroupTasksWithBadges`.
  - `ReleasedProgressModelTests.testTheLineCountsDownFromEtaAt`: the same inputs at
    `now + 30 min` give a 30-minute shorter remaining time.
  - `ReleasedProgressModelTests.testNoReleasedTasksBuildsNothing`.
  - `ReleasedProgressModelTests.testPausedSaysPaused`.
- [ ] **Step 2: Run and confirm they fail:** `./scripts/test-ios.sh`, using that script's
  filter mechanism for these classes. Read its usage line first.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests, then the renders.**
  - Render with `RENDER_INTAKE=1 ./scripts/test-ios.sh`, with a new
    `testDrawReleasedProgress` in the light and dark styles.
  - Open the PNGs and check the card, the countdown line and the wave rows.
- [ ] **Step 5: Commit:** `feat(phone): released-progress card and wave-map ETAs`

---

### Task 16: End-to-end check, perf numbers, follow-ups

**Files:**
- Modify: `docs/FOLLOWUPS.md`. Add three entries:
  - critical-path-first dispatch;
  - modelling account headroom in `ProjectETA`;
  - an estimate-accuracy report from `estimate-history.jsonl`.

- [ ] **Step 1: Run the full lanes.**
  - `./scripts/test-logic.sh` and `./scripts/test-unit.sh`. Expected: no failures.
  - Note: the `FleetServiceTests` codex new-session failure on m3 is environmental.
- [ ] **Step 2: Build and run a real swarm.**
  - Run `xcodegen` in the main checkout, then build Release.
  - In a scratch project, plan a small intake (about 6 tasks over 3 waves) and release it.
  - Launch with cap 2 and check:
    - the review bar and the launch sheet show an ETA;
    - the released bar shows "left · done ≈";
    - after wave 1 closes, the swarm log has a `.reestimate` entry;
    - `br show <id> --json` has the new `estimated_minutes`;
    - the inspector history shows "after wave 1".
- [ ] **Step 3: Measure live, and record the numbers.**
  - The simulation time per recompute on the LarkOS-sized change set. Log it with
    `os_signpost` or a timing log in `ETACoordinator`, and read it with `log show`. It must be
    under 5 ms.
  - The `project.swarm` push count during the run, against the number of closes, claims,
    re-estimates and pause/resume events. Read it from `PhoneLogs`/`FleetService` logging. The
    count must match the events, with no per-tick pushes.
  - If either cannot be measured, say which and why.
- [ ] **Step 4: Check the phone.** With the paired phone build, open the released intake. The
  card shows the ETA, the wave line and the per-task badges, and the line counts down.
- [ ] **Step 5: Commit:** `docs: task ETA follow-ups`
