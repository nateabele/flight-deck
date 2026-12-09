# Flight Control Parallel Intakes, Phase 1: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Each released intake gets its own swarm. A reconciler keeps those swarms alive: it
launches, refreshes membership, parks and wakes them. Every intake shows an honest state that
reads its own swarm. Phase 1 of the spec's phasing: per-intake swarms, the reconciler and
honest states. Lanes are always `.main`. There are no locks, integrator or coordinator.

**Architecture:**
- **IntakeKit (pure, logic lane):**
  - the `fd:<intake>:<tempId>` stamp and the gate predicate;
  - `SwarmMembership`, which works out membership from the live graph;
  - `ReconcilePlanner`, which turns intakes, the graph and swarm snapshots into actions and a
    per-task `TaskWhy`;
  - `IntakeDisplayStatus`, which derives the honest state from an `IntakeSwarmView`.
- **FlightDeck:**
  - `SwarmService` is re-keyed by swarm id, with at most one live swarm per `(project, intake)`.
  - `SwarmController` parks (`.idle`) instead of stopping, and adopts the claims a stopped
    swarm left behind.
  - `SwarmReconciler` is the app-owned supervisor. It runs every 20 s and on events, and it
    replaces `staffRelease`.
- **Surfaces:** the `project.swarms` wire event behind a new `swarms` capability, with
  `project.swarm` kept as a summed legacy view. Swarm commands take an optional swarm id. The CLI
  gains `swarm ls|why` and `--intake`. The Mac and phone show each intake's own swarm.

**Tech Stack:** Swift 6, SwiftUI (macOS and iOS), XCTest, `br` 0.6.0 (beads_rust), FleetKit wire.

**Spec:** `docs/superpowers/specs/2026-12-06-flight-control-parallel-intakes-design.md` (§1, §6 and §7, Phase 1 only)

## Global Constraints

- **Reconciler period:** 20 s (spec range 15–30 s). It also runs once at app start and on every
  task-store or swarm event. Event passes are coalesced to at most one per 1 s.
- **Unstaffed:** a ready, admitted task with no live agent and no stated reason (a pause, a cap
  or full pool, a hand stop) for 300 s or more. Attention: yes.
- **Stuck-detector SLAs:**
  - unclaimed ready work: 300 s (this is Unstaffed);
  - idle holder: 600 s (Stalled);
  - a pause the system chose: attention at 1,800 s.
- **Silent holder:** no activity change (`SwarmHost.lastActiveAt`) for 1,800 s means Stalled.
  This is the §4 30-minute row, applied to the activity signals that exist today.
- **Waiting on gate:** attention only after 86,400 s (24 h).
- **Stamp:** br `external_ref` = `fd:<intake UUID uuidString>:<tempId>`. br 0.6.0 enforces unique
  `external_ref`. A duplicate `create` exits 7 with stdout `External reference '<ref>' already
  exists on issue <id>` (probed 2026-12-06). Never overwrite an `external_ref` that is not a
  Flight Deck stamp.
- **Gate:** a task whose status is `deferred`, or that has the label `need` or
  `external-dependency`. Gates are never admitted and never traversed.
- **Membership:**
  - the intake's own open non-gate tasks (by stamp, falling back to `release.idMap`);
  - plus open non-gate transitive prerequisites that no other live intake owns.
  - A prerequisite two intakes share goes to the intake with the earliest `releasedAt`.
- **Identity:** at most one live swarm (state ≠ `stopped`) per `(project, intake)`, and at most
  one live swarm with no intake per project. An agent is never reused across swarms.
- **Lanes:**
  - Phase 1 always writes `SwarmLane.main` and never creates a branch or worktree.
  - The rules kept for Phase 3: main when no other swarm in the project is live (running, paused
    or idle), otherwise a branch. The branch is `fc/<intake-slug>-<id8>`. The worktree is
    `<repo-parent>/<repo-name>.fc/<intake-slug>`. A lane never changes once chosen.
- **Persistence:**
  - `swarms.json` becomes `v: 2`. An older build moves it aside under the existing L3 rule.
  - Reconciler timers live in `reconciler.json` (`v: 1`) beside it.
- **Wire compatibility:**
  - Old phones keep getting `project.swarm`, gated on `swarm`.
  - `project.swarms` is sent only to peers that claim `swarms`.
  - `swarm.pause/resume/stop` without `swarm` means every swarm in the project.
  - The `execution` raw value for Waiting on gate stays `waiting`.
  - Every new `WireSwarm` field is optional.
- **Terminology:** user-facing text says "task", never "bead". It says "agent", never "seat",
  and "Flight Control", never "flywheel" (`TerminologyGuardTests`).
- **Leak hook:** code and commit messages must not name private projects or people, or contain an
  absolute home path. The repo's leak hook lists the exact strings; run it before committing.
- **Commits:**
  - no Co-Authored-By or Claude trailer;
  - `git add` with explicit paths, never `git add -A`;
  - never push;
  - commit only in this worktree, and never touch the main checkout or another worktree.
- **Load-bearing files:** run `fdindex impact <file>` before editing `SwarmService.swift`,
  `SwarmController.swift`, `SwarmRecord.swift`, `IntakeDisplayStatus.swift`, `SessionStore.swift`,
  `Frames.swift`, `WireCoding.swift` and `FleetService.swift`.
- **Test commands:**
  - Logic lane: `FD_TEST_FILTER=<Class>[,<Class>] ./scripts/test-logic.sh` (log:
    `DerivedData/fd-logic-test.log`).
  - App tests: `FD_TEST_LOCAL=1 FD_TEST_FILTER=<Class> ./scripts/test-unit.sh`.
  - Phone: `FD_IOS_ONLY=<Class> scripts/test-ios.sh`.
  - `FD_TEST_FILTER` takes class names. New test files need `xcodegen generate`, which the test
    scripts run unless `FD_SKIP_BUILD=1` is set.

## Review Focus

1. **Two swarms claim from one task set.** A shared prerequisite admitted to both intakes, or an
   older swarm's widened list surviving the re-key.
   - Pinned by `SwarmMembershipTests.testASharedPrerequisiteGoesToTheEarliestReleasedIntake`
     (Task 3).
   - Pinned by `SwarmReconcilerTests.testTwoIntakesNeverAdmitTheSameTask` (Task 9).
2. **The reconciler fights the maintainer.** A swarm stopped from the menu is relaunched 20 s
   later.
   - Pinned by `ReconcilePlannerTests.testAHandStoppedSwarmIsNotRelaunched` (Task 8).
   - Pinned by `SwarmReconcilerTests.testAStopFromTheMenuStaysStoppedAcrossPasses` (Task 9).
3. **A claim is orphaned by stop, park or relaunch.** Its agent leaves the record while br still
   says `in_progress`.
   - Pinned by `SwarmClaimAdoptionTests.testAStopThenRelaunchLeavesNoClaimUntracked` (Task 7).
   - Pinned by `SwarmControllerCompletionTests.testParkingRetiresOnlyIdleAgents` (Task 6).
4. **Restored swarms resume too early or never.** Too early means claiming before membership is
   recomputed. Never means a restored swarm waits on a pass that never comes.
   - Pinned by `SwarmReconcilerTests.testRestoredSwarmsResumeOnlyAfterTheFirstPass` (Task 9).
   - Pinned by `SwarmReconcilerTests.testARestoredSwarmResumesEvenWhenNoIntakeHasWork` (Task 9).
5. **An older phone loses the socket or loses control.** It is sent `project.swarms`, or the
   project-form pause stops working.
   - Pinned by `SwarmWireEmissionTests.testAnOldPeerGetsOnlyProjectSwarm` (Task 12).
   - Pinned by `FleetServiceTests.testASwarmPauseWithoutAnIdPausesEverySwarm` (Task 12).

---

### Task 0: Worktree setup (no commit)

- [ ] **Step 1: Copy the gitignored build inputs from the main checkout.** Use APFS clones and
  read only from the main checkout.
  ```bash
  M=$(git -C "$PWD" worktree list --porcelain | sed -n '1s/^worktree //p')   # the main checkout
  W=$(git rev-parse --show-toplevel)                                            # this worktree
  cp -c "$M/scripts/local.env" "$W/scripts/local.env"
  mkdir -p "$W/build" && cp -Rc "$M/build/hostd-release" "$W/build/"
  for d in fd-abduco-artifacts boringssl-artifacts ghostty-artifacts fdindex-artifacts; do cp -Rc "$M/vendor/$d" "$W/vendor/"; done
  ```
- [ ] **Step 2: Generate the project.** In `$W`, run `xcodegen generate`.
- [ ] **Step 3: Baseline.**
  - Run `FD_TEST_FILTER=SwarmRecordTests,IntakeDisplayStatusTests ./scripts/test-logic.sh`.
    Expected: PASS.
  - Run `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmServiceTests,SwarmWireStartTests ./scripts/test-unit.sh`.
    Expected: PASS.
  - If either fails, stop and report. Do not plan around a red baseline.

### Task 1: Stamp, external_ref and gate model (IntakeKit)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Swarm/IntakeStamp.swift`
- Modify: `Sources/IntakeKit/GraphSnapshot.swift` (add `BeadSnapshot.externalRef`, plus `external_ref` in `ListEnvelope.Issue`)
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/IntakeStampTests.swift` (new), `Tests/IntakeKitTests/Intake/GraphSnapshotTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct IntakeStamp: Equatable, Sendable {
      public let intake: UUID; public let tempId: String
      public init(intake: UUID, tempId: String)
      public var externalRef: String                       // "fd:\(intake.uuidString):\(tempId)"
      public static func parse(_ ref: String?) -> IntakeStamp?   // case-insensitive UUID, splits on the first two ":" only
      /// The (task id, ref) pairs a backfill writes: idMap entries whose bead exists, is not tombstoned and has no external_ref.
      public static func backfill(intake: UUID, idMap: [String: String], graph: GraphSnapshot) -> [(id: String, ref: String)]
  }
  public enum TaskGate {
      public static let labels: Set<String> = ["need", "external-dependency"]
      public static func isGate(_ bead: BeadSnapshot) -> Bool
  }
  // BeadSnapshot: public var externalRef: String?   — decoded from br list, never encoded (like `description`)
  ```

- [ ] **Step 1: Write failing tests.**
  ```swift
  func testRoundTrip() { let id = UUID(uuidString: "6F1C2B9A-0000-4000-8000-000000000001")!
      let s = IntakeStamp(intake: id, tempId: "n1")
      XCTAssertEqual(s.externalRef, "fd:6F1C2B9A-0000-4000-8000-000000000001:n1")
      XCTAssertEqual(IntakeStamp.parse(s.externalRef), s)
      XCTAssertEqual(IntakeStamp.parse("fd:6f1c2b9a-0000-4000-8000-000000000001:n1"), s) }
  func testTempIdWithAColonSurvives() { XCTAssertEqual(IntakeStamp.parse("fd:\(id.uuidString):n:1")?.tempId, "n:1") }
  func testForeignRefsAreNotStamps() { XCTAssertNil(IntakeStamp.parse("gh-123")); XCTAssertNil(IntakeStamp.parse("fd:nope:n1")); XCTAssertNil(IntakeStamp.parse(nil)) }
  func testBackfillSkipsStampedForeignAndMissingTasks() {
      // graph: a1 externalRef nil, a2 externalRef "gh-9", a3 tombstone; idMap ["a":"a1","b":"a2","c":"a3","d":"gone"]
      XCTAssertEqual(IntakeStamp.backfill(intake: id, idMap: map, graph: g).map(\.id), ["a1"]) }
  func testGates() { XCTAssertTrue(TaskGate.isGate(BeadSnapshot(id: "g", title: "G", status: "deferred")))
      XCTAssertTrue(TaskGate.isGate(BeadSnapshot(id: "g", title: "G", status: "open", labels: ["external-dependency"])))
      XCTAssertFalse(TaskGate.isGate(BeadSnapshot(id: "t", title: "T", status: "open"))) }
  // GraphSnapshotTests
  func testListDecodesExternalRefAndNeverEncodesIt() // decode list with "external_ref":"fd:…:n1" → beads["a"]?.externalRef == "fd:…:n1";
                                                      // String(data: encode(snapshot)) does not contain "external"
  ```
- [ ] **Step 2: Run** `FD_TEST_FILTER=IntakeStampTests,GraphSnapshotTests ./scripts/test-logic.sh`.
  Expected: FAIL (`IntakeStamp` is undefined).
- [ ] **Step 3: Implement** both files. `backfill` returns pairs sorted by id.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/IntakeKit/FlightControl/Swarm/IntakeStamp.swift Sources/IntakeKit/GraphSnapshot.swift Tests/IntakeKitTests/FlightControlL3/Swarm/IntakeStampTests.swift Tests/IntakeKitTests/Intake/GraphSnapshotTests.swift`
  then `git commit -m "feat(fc): intake stamp, external_ref and gate model"`.

### Task 2: Release stamps tasks, and the backfill writer

**Files:**
- Modify: `Sources/FlightDeck/Intake/BeadWriter.swift` (the `.create` arm, about :76-105)
- Modify: `Sources/FlightDeck/Intake/IntakeService.swift:2915` (pass `stampIntake: id`)
- Create: `Sources/FlightDeck/Intake/IntakeStampWriter.swift`
- Test: `Tests/FlightDeckTests/Intake/BeadWriterTests.swift`, `Tests/FlightDeckTests/Intake/IntakeStampWriterTests.swift` (new)

**Interfaces:**
- Consumes: `IntakeStamp` (Task 1).
- Produces:
  ```swift
  // BeadWriter
  init(runner: FlywheelProcessRunner = SystemFlywheelProcessRunner(), brPath: String = "br", actor: String,
       planSlug: String? = nil, stampIntake: UUID? = nil)
  /// The id br names when a create was refused because `ref` already exists; nil for any other failure.
  static func duplicateStampOwner(_ stdout: String, ref: String) -> String?
  struct IntakeStampWriter {
      let runner: FlywheelProcessRunner; let brPath: String
      /// `br update <id> --external-ref <ref> --actor flightdeck-intake:<intake>` for each `IntakeStamp.backfill` pair; returns ids written.
      func backfill(_ intakes: [Intake], graph: GraphSnapshot, project: String) async -> [String]
  }
  ```

- [ ] **Step 1: Write failing tests.** Use `RecordingRunner` (`BeadWriterTests.swift:9`).
  - `testCreateCarriesTheIntakeStamp`: `BeadWriter(…, stampIntake: id)`. Assert that
    `r.calls[0]` contains `"--external-ref"` followed by `"fd:\(id.uuidString):n1"`.
  - `testNoStampWithoutAnIntake`: `r.calls[0]` does not contain `"--external-ref"`.
  - `testADuplicateStampReusesTheExistingTask`: replies
    `["br create": ("{\n  \"error\": {\n    \"code\": \"CONFIG_ERROR\",\n    \"message\": \"Configuration error: External reference 'fd:\(id.uuidString):n1' already exists on issue fd-abc\"\n  }\n}", 7), "br sync": ("", 0)]`.
    Assert `out.error == nil` and `out.idMap == ["n1": "fd-abc"]`.
  - `testAnotherCreateFailureStillFails`: exit 7 with a different message. Assert
    `out.error != nil`.
  - `IntakeStampWriterTests.testBackfillStampsOnlyUnstampedReleasedTasks`: graph `a1` has no
    ref, `a2` has ref `"gh-9"`. Assert `calls == [["br","update","a1","--external-ref","fd:\(id.uuidString):a","--actor","flightdeck-intake:\(id.uuidString)"]]`
    and the return value is `["a1"]`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=BeadWriterTests,IntakeStampWriterTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.**
  - `exec` must hand the raw stdout of a failed create to `duplicateStampOwner`. Its
    `ExecFailure` keeps only the first line today, so add an `ExecFailure.stdout` field.
  - In `IntakeService.release`, construct `BeadWriter(…, stampIntake: id)`.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeck/Intake/BeadWriter.swift Sources/FlightDeck/Intake/IntakeService.swift Sources/FlightDeck/Intake/IntakeStampWriter.swift Tests/FlightDeckTests/Intake/BeadWriterTests.swift Tests/FlightDeckTests/Intake/IntakeStampWriterTests.swift`
  then `git commit -m "feat(fc): release stamps tasks with fd:<intake>:<tempId>"`.

### Task 3: Membership as a query (IntakeKit)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Swarm/SwarmMembership.swift`
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/SwarmMembershipTests.swift` (new)

**Interfaces:**
- Consumes: `IntakeStamp`, `TaskGate`, `IntakeDisplayStatus.isClosed`.
- Produces:
  ```swift
  public struct ReleasedIntakeRef: Equatable, Sendable {
      public var id: UUID; public var project: String; public var releasedAt: Date; public var idMap: [String: String]
      public init(id: UUID, project: String, releasedAt: Date, idMap: [String: String])
  }
  public enum SwarmMembership {
      /// Task → owning intake, for every bead stamped by (or in the idMap of) one of `intakes`. The stamp wins.
      public static func owners(_ intakes: [ReleasedIntakeRef], graph: GraphSnapshot) -> [String: UUID]
      /// Intake → its admitted open non-gate task ids.
      public static func resolve(_ intakes: [ReleasedIntakeRef], graph: GraphSnapshot) -> [UUID: Set<String>]
  }
  ```
- **Algorithm:**
  1. Sort intakes by `(releasedAt, id.uuidString)`.
  2. For each intake, start from its owned beads that are open and not gates.
  3. Run a BFS over `graph.edges`, from `dependent` to `dependency`. Skip a dependency that is
     closed or tombstoned, is a gate, is missing from `graph.beads`, is owned by another intake,
     or was already admitted by an earlier intake. Admit every other dependency and keep
     walking from it.

- [ ] **Step 1: Write failing tests.** Fixture: `A` released at `t0`, `B` at `t0 + 60`.
  - `testOwnOpenTasksAreMembersAndClosedOnesAreNot`: `XCTAssertEqual(m[A], ["a1"])`, where `a2`
    is closed.
  - `testAnOpenPrerequisiteOutsideTheIntakeIsAdmittedTransitively`: edges `a1→p1`, `p1→p2`.
    Assert `m[A] == ["a1","p1","p2"]`.
  - `testAGateIsNeverAdmittedAndNotTraversed`: `a1→g1` (deferred), `g1→p3`. Assert
    `m[A] == ["a1"]`.
  - `testAPrerequisiteAddedAfterReleaseIsPickedUp`: idMap `["a":"a1"]` and a new edge
    `a1→p9`. Assert `m[A]!.contains("p9")`.
  - `testASharedPrerequisiteGoesToTheEarliestReleasedIntake`: `a1→p1`, `b1→p1`. Assert
    `m[A] == ["a1","p1"]` and `m[B] == ["b1"]`.
  - `testAnotherLiveIntakesOwnTaskIsNotAdmittedOrTraversed`: `b1→a1`, `a1→p1`. Assert
    `m[B] == ["b1"]` and `m[A] == ["a1","p1"]`.
  - `testAStampedTaskOutsideTheIdMapIsOwned`: `x1.externalRef = "fd:\(A):x"`. Assert
    `owners[x1] == A` and `m[A]!.contains("x1")`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=SwarmMembershipTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the algorithm above.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/IntakeKit/FlightControl/Swarm/SwarmMembership.swift Tests/IntakeKitTests/FlightControlL3/Swarm/SwarmMembershipTests.swift`
  then `git commit -m "feat(fc): swarm membership as a query over the live graph"`.

### Task 4: Swarm identity: lane, idle state, stop cause, store v2

**Files:**
- Modify: `Sources/IntakeKit/FlightControl/Swarm/SwarmRecord.swift`
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmStore.swift` (`fileVersion = 2`)
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift:74-78, :513-517` (exhaustive switches)
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/SwarmRecordTests.swift`, `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmStoreTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum SwarmState: String, Codable, Sendable, Equatable { case running, paused, draining, idle, stopped }
  public enum SwarmLane: Equatable, Sendable, Codable {           // {"main":true} | {"branch":"fc/…","worktree":"/…"}; other shapes throw
      case main; case branch(name: String, worktree: String) }
  public enum SwarmStopCause: String, Codable, Sendable { case byHand, finished, turnedOff }
  public struct SwarmKey: Hashable, Sendable { public let project: String; public let intake: UUID? }
  extension SwarmFilter { public var intakeID: UUID? { get }; public var intakeTasks: [String]? { get } }
  // SwarmRecord additions (decodeIfPresent with these defaults):
  public var lane: SwarmLane = .main
  public var waitingOn: [String] = []
  public var stopCause: SwarmStopCause? = nil
  public var intake: UUID? { filter.intakeID }
  public var key: SwarmKey { SwarmKey(project: project, intake: intake) }
  // SwarmLogEntry.Kind gains: park, wake, adopt
  ```

- [ ] **Step 1: Write failing tests.**
  - `testARecordWrittenBeforeLanesDecodesAsMain`: decode the existing record fixture JSON,
    which has no `lane`, `waitingOn` or `stopCause` keys. Assert `lane == .main`,
    `waitingOn == []` and `stopCause == nil`.
  - `testABranchLaneRoundTrips`: `.branch(name: "fc/history-6f1c2b9a", worktree: "/r/repo.fc/history")`.
  - `testAnUnknownLaneShapeIsRefused`: `{"lane":{"weird":1}}` throws.
  - `testIntakeAndKeyComeFromTheFilter`: `.intake(id: A, tasks: ["t"])` gives
    `intake == A` and `key == SwarmKey(project: p, intake: A)`. `.allReady` gives
    `intake == nil`.
  - `testIdleAndStopCauseRoundTrip`.
  - `SwarmStoreTests.testTheStoreWritesVersion2AndReadsVersion1`: `save` writes `"v":2`. A
    hand-written `{"v":1,"swarms":[…]}` loads with the same records.
- [ ] **Step 2: Run** `FD_TEST_FILTER=SwarmRecordTests ./scripts/test-logic.sh` and
  `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmStoreTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.**
  - In `SwarmController.tick`, `.idle` goes with `.paused, .stopped: break`.
  - In `claimAndPrompt`, `.idle` goes with `.paused, .draining: becomeIdle`.
  - Fix the stale doc comment at `SwarmRecord.swift:3-5`. It says a restored swarm "never
    resumes on its own".
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/IntakeKit/FlightControl/Swarm/SwarmRecord.swift Sources/FlightDeck/FlightControl/Swarm/SwarmStore.swift Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift Tests/IntakeKitTests/FlightControlL3/Swarm/SwarmRecordTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmStoreTests.swift`
  then `git commit -m "feat(fc): swarm lane, idle state and stop cause; swarms.json v2"`.

### Task 5: SwarmService keyed by swarm, one live swarm per intake

**Files:**
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift`
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift`. Replace `admit` (:215-224) with `setMembers`.
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmWireStart.swift`. The `liveRecord` (:167-170), `start` (:65) and `staffRelease` (:101-119) checks become per intake, and `ReleaseStaffing.admitted` is removed.
- Modify: `Sources/FlightDeck/FlightControl/FlightControlComposition.swift:222, :250`. The holder and liveness checks use `record(holdingTask:project:)`.
- Test: `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmServiceTests.swift`, `SwarmWireStartTests.swift`

**Interfaces:**
- Consumes: `SwarmKey`, `SwarmRecord.key` (Task 4).
- Produces (`SwarmService`):
  ```swift
  private(set) var records: [UUID: SwarmRecord]; private var controllers: [UUID: SwarmController]
  func record(id: UUID) -> SwarmRecord?
  func records(forProject path: String) -> [SwarmRecord]               // createdAt order, stopped included
  func liveRecords(forProject path: String) -> [SwarmRecord]
  func record(project path: String, intake: UUID?) -> SwarmRecord?     // newest for that key
  func liveRecord(project path: String, intake: UUID?) -> SwarmRecord?
  func record(holdingTask task: String, project path: String) -> SwarmRecord?
  func controller(id: UUID) -> SwarmController?
  @discardableResult func launch(project: String, cap: Int, poolCaps: [String: Int], filter: SwarmFilter, autoCap: Bool = false) -> SwarmRecord?
  @discardableResult func pause(swarm: UUID) -> Bool   // likewise resume(swarm:), drain(swarm:), stop(swarm:)
  @discardableResult func pause(project: String) -> Bool  // every live swarm there; true when any; likewise resume/drain/stop(project:)
  @discardableResult func setMembers(swarm: UUID, tasks: [String], waitingOn: [String], autoCap: Int?) -> Bool
  func allAgentSnapshots() -> [SwarmAgentSnapshot]
  func summary(swarm: UUID, eta: (UUID) -> ETASnapshot? = { _ in nil }) -> SwarmHeaderSummary?
  /// Transitional, removed in Task 14: the newest live record in the project, else the newest record.
  func record(forProject path: String) -> SwarmRecord?
  /// Transitional, removed in Task 14: `summary(swarm:)` of that same record.
  func summary(forProject path: String, eta: (UUID) -> ETASnapshot? = { _ in nil }) -> SwarmHeaderSummary?
  // SwarmController
  @discardableResult func setMembers(_ tasks: [String], waitingOn: [String], autoCap: Int?) -> Bool  // replaces the list, keeps the intake id
  ```
- The per-project caches stay keyed by project: `handoffTasks`, `cachedNeedBlockers` and
  `cachedOpenNeeds`. `agentSnapshots`, `blockers`, `turnOff` and `recordHandoff` iterate every
  record in the project, or find the record that holds the session. `turnOff` stops with cause
  `.turnedOff`.
- On restore, two live records with one key cannot normally happen. If they do, the older one
  is stopped and its log says `"a newer swarm runs this intake"`.

- [ ] **Step 1: Write failing tests** (`SwarmServiceTests`):
  - `testOneLiveSwarmPerIntakeAndOneWithNoIntake`: launch `A`, then `A` again (nil), then
    `B`, then `.allReady`, then `.allReady` again (nil). Assert
    `records(forProject: p).count == 3`. Rename `testAtMostOneLiveSwarmPerProject` to this
    test, keeping its project-spelling assertion.
  - `testPauseBySwarmIdTouchesOnlyThatSwarm`: assert `record(id: a)?.state == .paused` and
    `record(id: b)?.state == .running`.
  - `testTheProjectFormPausesEverySwarm`: the call returns `true` and both swarms are paused.
    `pause(project: "/tmp/none")` returns `false`.
  - `testSetMembersReplacesTheListAndKeepsTheIntake`: assert
    `filter == .intake(id: A, tasks: ["t2","t3"])` and `waitingOn == ["Sign-off"]`.
  - `testRecordHoldingTaskFindsTheRightSwarm`.
  - `testOnTickGetsEveryAgentOnceAcrossTwoSwarms`: two swarms with one working agent each.
    Assert that `onTick` receives exactly two snapshots.
  - In `SwarmWireStartTests`, replace the widening tests with
    `testASecondIntakeGetsItsOwnSwarm`: `staffRelease(second)` returns `.started`, and the
    project has two live records with intakes `[first, second]`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmServiceTests,SwarmWireStartTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.** Run `fdindex impact Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift`
  first. `launch` replaces a stopped record of the same key.
- [ ] **Step 4: Run** the same filter plus every class matching
  `rg -l 'class .*Swarm.*Tests' Tests/FlightDeckTests`. Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift Sources/FlightDeck/FlightControl/Swarm/SwarmWireStart.swift Sources/FlightDeck/FlightControl/FlightControlComposition.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmServiceTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmWireStartTests.swift`
  then `git commit -m "feat(fc): one swarm per intake; service keyed by swarm id"`.

### Task 6: Park instead of stopping while work waits

**Files:**
- Modify: `Sources/IntakeKit/FlightControl/Swarm/SwarmPlanner.swift`
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift`. Change `fillSlots` (:183-188), `pause` (:192) and `stop` (:239).
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift`. Add `wake(swarm:)`, and make the menu `stop` record `.byHand`.
- Modify: `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmTestSupport.swift`. Add `FakeSwarmBackend.statusListFails`.
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/SwarmPlannerEndingTests.swift` (new), `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmControllerCompletionTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum SwarmEnding: Equatable, Sendable { case keepGoing, park, finish }
  extension SwarmPlanner {
      /// members nil (.allReady) → .finish; statuses nil → .keepGoing; any member not closed/tombstone → .park; else .finish.
      public static func ending(members: [String]?, statuses: [String: String]?) -> SwarmEnding }
  // SwarmController
  func park()                                         // .idle; retires idle agents (lease released, .done, marker "swarm idle"); logs .park
  func wake() async                                   // .idle → .running; logs .wake; ticks
  func stop(reason: String, cause: SwarmStopCause = .byHand)
  // SwarmService
  @discardableResult func wake(swarm: UUID) -> Bool
  ```
- `pause()` is now also allowed from `.idle`. When `SwarmPlanner.isFinished` holds, `fillSlots`
  reads `taskStatuses` once and acts on `ending`:
  - `.finish` stops with `"every task is closed"` (`.allReady`: `"nothing left to do"`) and
    cause `.finished`;
  - `.park` calls `park()`;
  - `.keepGoing` does nothing.

- [ ] **Step 1: Write failing tests.**
  - `SwarmPlannerEndingTests`:
    ```swift
    XCTAssertEqual(SwarmPlanner.ending(members: nil, statuses: [:]), .finish)
    XCTAssertEqual(SwarmPlanner.ending(members: ["t1"], statuses: nil), .keepGoing)
    XCTAssertEqual(SwarmPlanner.ending(members: ["t1","t2"], statuses: ["t1": "open", "t2": "closed"]), .park)
    XCTAssertEqual(SwarmPlanner.ending(members: ["t1","t2"], statuses: ["t1": "tombstone", "t2": "closed"]), .finish)
    XCTAssertEqual(SwarmPlanner.ending(members: ["t1"], statuses: [:]), .park)   // unknown to the read is not closed
    ```
  - `SwarmControllerCompletionTests`:
    - `testASwarmWhoseWorkWaitsOnAGateParksInsteadOfStopping`: filter `.intake(A, ["t1","t2"])`,
      `ready = []`, `t1` open and `t2` closed. Assert `state == .idle`, `stopCause == nil`, a
      `.park` log entry and no `.stop` entry.
    - `testParkingRetiresOnlyIdleAgents`: an idle agent with lease L ends up `.done` with
      `allocator.released == [L]`. No agent holding a task is retired.
    - `testAParkedSwarmWakesAndClaims`: `wake()` with `ready = [t1]` gives
      `claims.map(\.task) == ["t1"]` and `state == .running`.
    - `testItStopsOnlyWhenEveryMemberIsClosed`: gives `.stopped` with `stopCause == .finished`.
    - `testAnUnreadableStatusNeitherParksNorStops`: with `statusListFails = true`, the state
      stays `.running`.
    - `testAStopFromTheMenuIsByHand`: `service.stop(swarm:)` gives `stopCause == .byHand`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=SwarmPlannerEndingTests ./scripts/test-logic.sh` and
  `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmControllerCompletionTests,SwarmServiceTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/IntakeKit/FlightControl/Swarm/SwarmPlanner.swift Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmTestSupport.swift Tests/IntakeKitTests/FlightControlL3/Swarm/SwarmPlannerEndingTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmControllerCompletionTests.swift`
  then `git commit -m "feat(fc): a swarm parks idle while work waits; stops only when every task is closed"`.

### Task 7: Claims survive stop and relaunch; restored swarms wait for the first pass

**Files:**
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift` (add `adopt(from:)`)
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift`. In `launch`, adopt before the first tick. In `rebuildControllers` (:319-331), stop calling `resumeAfterRestart`. Add `resumeRestored()`.
- Test: `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmClaimAdoptionTests.swift` (new), `SwarmServiceTests.swift`

**Interfaces:**
- Produces:
  ```swift
  // SwarmController
  /// Agents of `previous` (the stopped record this launch replaces) still holding a claim become this swarm's working
  /// agents (marker "adopted", a lease from the allocator when one is free, else excludedFromReuse). Returns adopted task ids.
  func adopt(from previous: SwarmRecord) async -> [String]
  // SwarmService
  /// Resumes every swarm the restart paused (restart banner). Called by the reconciler after its first pass.
  func resumeRestored() async
  private(set) var awaitingFirstPass: Bool   // true from init until resumeRestored() runs
  ```
- An agent is adopted when its state is `.done`, its marker is not `"tab closed"`, `task` is
  set, and `status(task)` is `in_progress` with assignee equal to its name. An unreadable
  status also adopts (`taskSetChanged` corrects it later). A closed task, or one held by
  someone else, is skipped. An adopted agent whose tab is gone is returned by the next sweep.

- [ ] **Step 1: Write failing tests.**
  - `testARelaunchAdoptsClaimsTheStoppedSwarmLeft`: a stopped record for `A` with
    `BlueLake(.done, task "t1")`, and `t1` in progress for BlueLake. `launch(A)` then
    `settle`. Assert that BlueLake is `.working` with `task == "t1"` and marker `"adopted"`,
    that `backend.claims` does not contain `t1`, and that the log has `.adopt`.
  - `testAnAdoptedAgentWhoseTabIsGoneGivesTheClaimBack`: `host.existing` lacks BlueLake. Assert
    `backend.returned == ["t1"]`.
  - `testAClaimNowHeldBySomeoneElseIsNotAdopted`, `testAClosedTaskIsNotAdopted`.
  - `testAStopThenRelaunchLeavesNoClaimUntracked`: after `stop(swarm:)` and `launch(A)`, every
    in-progress `backend.statuses` entry has a live agent in `liveRecord(project:intake:A)`.
  - `SwarmServiceTests.testRestoredSwarmsStayPausedUntilResumeRestored`. This replaces
    `testRestoredSwarmsAreReconciledOnceThenResumed`.
    - After `settle`: `state == .paused`, `banner == SwarmStore.restartBanner` and
      `returned == ["fx-1"]`.
    - After `await s.resumeRestored()`: `state != .paused` and `banner == nil`.
    - A swarm that was hand-paused before the restart stays paused.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmClaimAdoptionTests,SwarmServiceTests,SwarmControllerRestartTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmClaimAdoptionTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmServiceTests.swift`
  then `git commit -m "feat(fc): relaunch adopts claims; restored swarms wait for the first pass"`.

### Task 8: ReconcilePlanner and TaskWhy (IntakeKit)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Swarm/ReconcilePlanner.swift`
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/ReconcilePlannerTests.swift` (new)

**Interfaces:**
- Consumes: `SwarmMembership`, `ReleasedIntakeRef`, `TaskGate`, `SwarmState`, `SwarmStopCause`.
- Produces:
  ```swift
  public struct ReconcileSwarm: Equatable, Sendable {
      public var id: UUID; public var intake: UUID?; public var state: SwarmState; public var stopCause: SwarmStopCause?
      public var banner: String?; public var members: [String]; public var waitingOn: [String]
      public var working: [String: String]      // task → agent name (live working agents)
      public var starting: Set<String>          // pendingClaim, in-flight launches, starting agents
      public var waiting: [String: String]      // task → the controller's reason (cap, pool full)
      public var unroutable: [String: String] }
  public enum ReconcileAction: Equatable, Sendable {
      case launch(intake: UUID, members: [String])
      case setMembers(swarm: UUID, members: [String], waitingOn: [String])
      case wake(swarm: UUID) }
  public enum TaskWhy: Equatable, Sendable {
      case running(agent: String), starting, closed, waitingOnGate(id: String, title: String), waitingOnTask(id: String, title: String)
      case heldOutside(assignee: String), noSwarm(String), swarmPaused(byHand: Bool, banner: String?), swarmIdle
      case waiting(String), unroutable(String), unstaffed, notAdmitted
      public var line: String
      public var countsAsUnstaffed: Bool }        // unstaffed, unroutable, swarmIdle, noSwarm(any reason but "stopped by hand")
  public struct ReconcilePlan: Equatable, Sendable {
      public var actions: [ReconcileAction]; public var why: [String: TaskWhy]
      public var waitingOn: [UUID: [String]]      // intake → titles holding it, only when nothing can start
      public var unstaffed: [UUID: Set<String>]
      public var members: [UUID: Set<String>] }
  public enum ReconcilePlanner {
      public static func isReady(_ id: String, in graph: GraphSnapshot) -> Bool  // status "open", not a gate, every dependency closed/tombstone
      public static func plan(intakes: [ReleasedIntakeRef], graph: GraphSnapshot, swarms: [ReconcileSwarm],
                              refusals: [UUID: String]) -> ReconcilePlan }
  ```
- **`TaskWhy.line`, exact strings:**
  - `"running: \(agent) is on it"`
  - `"starting: an agent is being started for it"`
  - `"closed"`
  - `"waiting on gate \(id) (\(title))"`
  - `"waiting on \(id) (\(title)) to close"`
  - `"claimed by \(assignee), which no swarm runs"`
  - `"no swarm: \(reason)"`
  - byHand: `"its swarm is paused"`; otherwise: `"its swarm paused itself: \(banner ?? "")"`
  - `"its swarm is idle and wakes on the next pass"`
  - `"waiting: \(reason)"`
  - `"cannot be routed: \(reason)"`
  - `"ready with no agent and no reason; shown as Unstaffed after 5 minutes"`
  - `"no live intake admits it"`
- **Rules, per intake in release order:**
  - Pick the live swarm with that intake, else the newest stopped one.
  - **No live swarm and some member ready:** emit `.launch` unless the newest stopped swarm has
    `stopCause == .byHand`. Then the ready tasks' why is `.noSwarm("stopped by hand")`.
    Otherwise their why is `.noSwarm(refusals[intake] ?? "launching")`.
  - **Live swarm:**
    - Emit `.setMembers` when the sorted members or `waitingOn` differ from the swarm's.
    - Emit `.wake` when the swarm is `.idle` and a member is ready.
  - **Why, first match:** closed; working; starting; not ready because of a gate (first open
    gate dependency, by id); not ready because of an open task; `in_progress` but not this
    swarm's (`heldOutside`); paused; idle; `waiting[t]`; `unroutable[t]`; `unstaffed`.
  - **`waitingOn[intake]`:** the sorted titles of the open dependencies of open own tasks. It
    is set only when no member is ready, `in_progress` or starting.

- [ ] **Step 1: Write failing tests.** Fixture: `A` released at `t0`, `B` at `t0 + 60`.
  - `testAnIntakeWithReadyWorkAndNoSwarmIsLaunched`: assert
    `plan.actions == [.launch(intake: A, members: ["a1"])]`.
  - `testAnIntakeWhoseWorkWaitsOnAGateIsNotLaunchedAndNamesTheGate`: `a1→g1`, where `g1` is
    deferred with title "Sign-off". Assert:
    - `actions == []`;
    - `waitingOn[A] == ["Sign-off"]`;
    - `why["a1"] == .waitingOnGate(id: "g1", title: "Sign-off")`, whose `line` is
      `"waiting on gate g1 (Sign-off)"`.
  - `testAReleaseWhileAnotherWaitsLaunchesOnlyTheNewcomer`: `A` waits on `g1` and `B`'s `b1`
    is ready. Assert `actions == [.launch(intake: B, members: ["b1"])]`.
  - `testAnIdleSwarmWakesWhenAMemberBecomesReady`: `actions` contains `.wake(swarm: S)`.
  - `testAHandStoppedSwarmIsNotRelaunched`: assert `actions == []`,
    `why["a1"] == .noSwarm("stopped by hand")` and `unstaffed[A] == []`.
  - `testAFinishedSwarmIsRelaunchedWhenATaskReopens`.
  - `testMembersAreRefreshedOnTheLiveSwarm`: swarm members are `["a1"]` and the graph adds
    `a1→p9` (p9 open and ready). Assert `actions == [.setMembers(swarm: S, members: ["a1","p9"], waitingOn: [])]`,
    because p9 can start, so nothing holds the intake.
  - `testARefusalCountsAsUnstaffedButAPauseOrACapDoesNot`:
    - `refusals[A] = "not_ready"` gives `unstaffed[A] == ["a1"]`.
    - A paused swarm gives `unstaffed[A] == []`.
    - `waiting["a1"] = "cap 2 reached"` gives `unstaffed[A] == []`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=ReconcilePlannerTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the rules above.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/IntakeKit/FlightControl/Swarm/ReconcilePlanner.swift Tests/IntakeKitTests/FlightControlL3/Swarm/ReconcilePlannerTests.swift`
  then `git commit -m "feat(fc): reconcile planner and per-task why"`.

### Task 9: SwarmReconciler replaces staffRelease

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Swarm/SwarmReconciler.swift`
- Modify: `Sources/FlightDeck/Intake/ReleasedTaskWatcher.swift`. Keep the whole `graph` of the last read (set where `snapshot` lands, near :160).
- Modify: `Sources/FlightDeck/Intake/IntakeService+Execution.swift`. Add `projectGraph(_:)` and `reconcileIntakes()`, plus an `onExecutionChanged` hook fired when `executionReads` changes.
- Modify: `Sources/FlightDeck/Intake/IntakeService.swift`. Add `isFlightControlOn: (String) -> Bool`.
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmWireStart.swift`. `start(…, members: [String]? = nil)`. Delete `staffRelease` and `ReleaseStaffing`.
- Modify: `Sources/FlightDeck/SessionStore.swift`.
  - Delete `staffRelease`, `releaseStaffer` and `releaseStaffingWarning` (:2921-2956).
  - `onReleased` (:3128-3130) calls `swarmReconciler.trigger()`.
  - Add `lazy var swarmReconciler` and `startSwarmReconciler()`.
  - `useSwarmService.onChange` and `onExecutionChanged` call `trigger()`.
- Modify: `Sources/FlightDeck/FlightDeckApp.swift:578`. Call `store.startSwarmReconciler()` after `FlightControlComposition.install`.
- Test: `Tests/FlightDeckTests/FlightControlL3/Swarm/ReconcilerTestSupport.swift` (new), `SwarmReconcilerTests.swift` (new), `Tests/FlightDeckTests/Intake/ReleasedTaskWatcherTests.swift`. Delete the staffing section of `SwarmWireStartTests.swift`.

**Interfaces:**
- Consumes: `ReconcilePlanner`, `SwarmService` (Tasks 5–7), `IntakeStampWriter` (Task 2), `SwarmWireStarter.start`.
- Produces:
  ```swift
  enum ReconcilerTiming { static let period: TimeInterval = 20; static let coalesce: TimeInterval = 1 }
  struct ReconcilerTimers: Codable, Equatable {
      var unstaffedSince: [UUID: Date] = [:]; var waitingSince: [UUID: Date] = [:]
      var systemPausedSince: [UUID: Date] = [:]; var orphanSince: [String: Date] = [:] }   // orphan key: "<project>|<task>"
  final class ReconcilerStateStore { init(root: URL); func load() -> ReconcilerTimers; func save(_ timers: ReconcilerTimers) }  // reconciler.json {"v":1,…}
  @MainActor final class SwarmReconciler {
      struct Inputs {
          var intakes: () -> [ReleasedIntakeRef]                      // released, not archived, Flight Control on
          var graph: (String) -> GraphSnapshot?                       // project key → last full read
          var service: () -> SwarmService?                            // built lazily; asked only when an intake has members
          var launch: (ReleasedIntakeRef, [String]) async -> String?  // refusal code, nil when launched
          var waveWidth: (UUID, Set<String>) -> Int?
          var backfill: (String, GraphSnapshot) async -> Void }       // once per project per app run
      init(inputs: Inputs, store: ReconcilerStateStore, clock: WatchClock?, now: @escaping () -> Date = Date.init)
      private(set) var passCount: Int; private(set) var firstPassDone: Bool
      private(set) var plans: [String: ReconcilePlan]; private(set) var timers: ReconcilerTimers
      var onChange: (() -> Void)?
      func pass() async            // one pass over every project; not re-entered (a trigger mid-pass sets dirty → one more)
      func trigger()               // coalesced event pass
      func clockTick()             // passes when now − lastPass ≥ 20 s
      func why(task: String, project: String) -> TaskWhy   // .notAdmitted when no plan names it
  }
  // ReleasedTaskWatcher: private(set) var graph: GraphSnapshot?
  // IntakeService: func projectGraph(_ projectPath: String) -> GraphSnapshot?; func reconcileIntakes() -> [ReleasedIntakeRef]
  // SwarmService: func reconcileSnapshots(forProject path: String) -> [ReconcileSwarm]
  ```
- **Pass:**
  1. For each project of `inputs.intakes()` that has a graph: backfill once, plan, then run the
     actions in order (`launch`, `setMembers` with `waveWidth`, `wake`). Keep refusals per
     intake, and clear one on success.
  2. Update the timers: set `unstaffedSince` when the plan's unstaffed set is non-empty and
     clear it when empty. `waitingSince` follows `waitingOn`. `systemPausedSince` is set while
     the intake's swarm is paused with a banner.
  3. Save the timers only when they changed.
  4. After the first pass, `await service?.resumeRestored()` (also when no intake exists) and
     set `firstPassDone`.

- [ ] **Step 1: Write failing tests.** `ReconcilerRig` copies `SwarmWireStartTests.rig()`. It
  adds `var graph: GraphSnapshot`, `var intakes: [ReleasedIntakeRef]` and a reconciler whose
  `launch` calls `starter.start(project:token:UUID(),intake:,cap:nil,poolCaps:nil,requireReady:false,members:)`.
  - `testAReleaseIsStaffedOnTheFirstPass`: after the pass and `settle`, `A`'s live record is
    `.running` and `claims.map(\.task) == ["a1"]`.
  - `testAGateClosingLaunchesTheWaitingIntake`:
    - The first pass gives `liveRecord(project:intake:A) == nil`.
    - Close `g1` and set `ready = [a1]`. After `trigger()`, `settle` and the pass, `A`'s
      record exists and `claims` contains `a1`.
  - `testAParkedSwarmIsWokenWithinOnePass`: the record goes from `.idle` to `.running` after
    one `clockTick()` at `now + 20`.
  - `testThePassRunsEvery20Seconds`: `clockTick()` at `+19` leaves `passCount == 1`, and at
    `+20` gives `passCount == 2`.
  - `testRestoredSwarmsResumeOnlyAfterTheFirstPass`: before the pass the state is `.paused`
    with the restart banner. After it the state is `.running`.
  - `testARestoredSwarmResumesEvenWhenNoIntakeHasWork`: an `.allReady` restored record with
    `intakes = []` is no longer paused after the first pass.
  - `testTwoIntakesNeverAdmitTheSameTask`: `a1→p1` and `b1→p1`. After the pass, the two
    records' `filter.intakeTasks` sets do not intersect.
  - `testAStopFromTheMenuStaysStoppedAcrossPasses`: `stop(swarm:)` then three
    `clockTick()`s. The live record stays nil and `why(task: "a1", …).line == "no swarm: stopped by hand"`.
  - `testTimersSurviveARestart`: a refused launch sets `unstaffedSince[A] == t0`. A new
    reconciler on the same store root loads `t0`.
  - `testFlightControlOffLaunchesNothing`: with `intakes = []`, `records(forProject:)` is empty.
  - `testBackfillRunsOncePerProject`: the backfill call count is 1 after two passes.
  - `ReleasedTaskWatcherTests.testTheWholeGraphOfTheLastReadIsKept`: `watcher.graph?.beads`
    includes a bead outside `ids`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmReconcilerTests,ReleasedTaskWatcherTests,SwarmWireStartTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.** Run `fdindex impact Sources/FlightDeck/SessionStore.swift` first.
  `isFlightControlOn` reads `preferences?.projectSettings(path).flywheelEnabled == true`.
- [ ] **Step 4: Run again.** Also run `rg -n 'staffRelease|releaseStaffer|admit\(project' Sources Tests`.
  Expected: PASS, and rg prints nothing.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeck/FlightControl/Swarm/SwarmReconciler.swift Sources/FlightDeck/Intake/ReleasedTaskWatcher.swift Sources/FlightDeck/Intake/IntakeService+Execution.swift Sources/FlightDeck/Intake/IntakeService.swift Sources/FlightDeck/FlightControl/Swarm/SwarmWireStart.swift Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift Sources/FlightDeck/SessionStore.swift Sources/FlightDeck/FlightDeckApp.swift Tests/FlightDeckTests/FlightControlL3/Swarm/ReconcilerTestSupport.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmReconcilerTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmWireStartTests.swift Tests/FlightDeckTests/Intake/ReleasedTaskWatcherTests.swift`
  then `git commit -m "feat(fc): swarm reconciler launches, refreshes, parks and wakes per-intake swarms"`.

### Task 10: Honest states: derive and words (IntakeKit, FleetKit)

**Files:**
- Modify: `Sources/IntakeKit/IntakeDisplayStatus.swift` (`derive`, :68-91)
- Create: `Sources/IntakeKit/FlightControl/Swarm/HolderHealth.swift`
- Modify: `Sources/FleetKit/IntakeWire.swift:79-88` (`executionWord`)
- Test: `Tests/IntakeKitTests/Intake/IntakeDisplayStatusTests.swift`, `Tests/IntakeKitTests/FlightControlL3/Swarm/HolderHealthTests.swift` (new), `Tests/FleetKitTests/IntakeExecutionWireTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum Execution: String, Sendable { case executing, starting, blocked, waitingOnYou, stalled, unstaffed, waiting, paused, completed }
  // words: Executing, Starting, Blocked, Waiting on you, Stalled, Unstaffed, Waiting on gate, Paused, Completed
  public enum HonestStateTiming { public static let unstaffedAfter: TimeInterval = 300, idleHolderAfter: TimeInterval = 600,
      silentHolderAfter: TimeInterval = 1_800, systemPauseAlertAfter: TimeInterval = 1_800, waitingAttentionAfter: TimeInterval = 86_400 }
  public struct IntakeSwarmView: Equatable, Sendable {
      public enum Pause: Equatable, Sendable { case none, byHand, system(banner: String, since: Date) }
      public var pause: Pause; public var active: Set<String>; public var starting: Set<String>; public var stalled: Set<String>
      public var runnable: Bool; public var unstaffedSince: Date?; public var waitingSince: Date?
      public init(pause: Pause = .none, active: Set<String> = [], starting: Set<String> = [], stalled: Set<String> = [],
                  runnable: Bool = false, unstaffedSince: Date? = nil, waitingSince: Date? = nil) }
  public enum HolderHealth: Equatable, Sendable { case live, stalled(String)
      public static func classify(tabExists: Bool, idle: Bool, lastActive: Date?, now: Date) -> HolderHealth }
  // IntakeDisplayStatus
  public let attentionAt: Date?     // when the state starts needing the human (distantPast = now); nil = never
  public func needsAttention(now: Date) -> Bool
  public static func derive(_ intake: Intake, taskStatuses: [String: String]?, blockedTasks: Set<String> = [],
                            swarmPaused: Bool = false, waitingTasks: Set<String> = [], waitingOn: [String] = [],
                            needTasks: Set<String> = [], swarm: IntakeSwarmView? = nil, now: Date = Date()) -> IntakeDisplayStatus
  ```
- **`swarm == nil`:** the old rules, unchanged. The view is nil only before the reconciler's
  first pass.
- **`swarm != nil`, open tasks present, first match wins:**
  1. blocked (today's rule);
  2. `waitingOnYou` (open ∩ needTasks);
  3. `stalled` (`!swarm.stalled.isEmpty`);
  4. `unstaffed` (`now − unstaffedSince ≥ 300`);
  5. `paused` (`pause != .none`, and work is running or ready);
  6. `waiting`: nothing can start, meaning `!runnable`, `active` and `starting` are both empty,
     and no own task is runnable;
  7. `executing` (`!active.isEmpty`);
  8. `starting`.
- **`attentionAt`:**
  - blocked, waitingOnYou, stalled and unstaffed: `.distantPast`;
  - waiting: `waitingSince + 86_400`;
  - paused `.system(_, since)`: `since + 1_800`;
  - everything else: nil.
- **`HolderHealth.classify`:**
  - no tab: `.stalled("its tab is gone")`;
  - idle and `lastActive ≤ now − 600`: `.stalled("idle for 10 minutes holding a task")`;
  - `lastActive ≤ now − 1_800`: `.stalled("silent for 30 minutes")`;
  - otherwise `.live`.

- [ ] **Step 1: Write failing tests.**
  ```swift
  func testAReadyTaskWithNoAgentIsStartingNotExecuting()   // view(runnable: true, unstaffedSince: now-60) → .starting
  func testUnstaffedAfterFiveMinutes()   // unstaffedSince now-300 → .unstaffed, needsAttention(now: now) true; now-299 → .starting
  func testExecutingNeedsALiveBusyAgent()                 // active ["t1"] → .executing
  func testAStalledHolderBeatsUnstaffedAndExecuting()     // stalled ["t1"], active ["t2"], unstaffedSince now-900 → .stalled
  func testAnOpenNeedIsWaitingOnYou()                     // needTasks ["t1"] → .waitingOnYou; word "Waiting on you"; attention
  func testWaitingOnGateNeedsYouOnlyAfter24Hours()        // waitingSince now-86_399 → .waiting, no attention; now-86_400 → attention; word "Waiting on gate"
  func testASystemPauseAlertsAfter30Minutes()             // .system("x", since: now-1_799) → .paused no attention; -1_800 → attention; .byHand never
  func testWorkOnAnAdmittedPrerequisiteIsExecutingNotWaiting() // waitingTasks = every own task, active ["p1"] → .executing
  func testWithoutASwarmViewTheOldRulesHold()             // swarm nil, a ready task → .executing
  // HolderHealthTests: one assertion per classify branch with the exact strings above; boundary at 599/600 and 1_799/1_800.
  // IntakeExecutionWireTests: executionWord("unstaffed") == "Unstaffed", "stalled" → "Stalled", "starting" → "Starting",
  //   "waitingOnYou" → "Waiting on you", "waiting" → "Waiting on gate"
  ```
  Update `testTheWordsAreOneVocabulary` to the nine words.
- [ ] **Step 2: Run** `FD_TEST_FILTER=IntakeDisplayStatusTests,HolderHealthTests,IntakeExecutionWireTests ./scripts/test-logic.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.** Run `fdindex impact Sources/IntakeKit/IntakeDisplayStatus.swift` first.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/IntakeKit/IntakeDisplayStatus.swift Sources/IntakeKit/FlightControl/Swarm/HolderHealth.swift Sources/FleetKit/IntakeWire.swift Tests/IntakeKitTests/Intake/IntakeDisplayStatusTests.swift Tests/IntakeKitTests/FlightControlL3/Swarm/HolderHealthTests.swift Tests/FleetKitTests/IntakeExecutionWireTests.swift`
  then `git commit -m "feat(fc): honest intake states: starting, unstaffed, stalled, waiting on you, waiting on gate"`.

### Task 11: Each intake reads its own swarm

**Files:**
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmReconciler.swift` (add `view(intake:)`)
- Modify: `Sources/FlightDeck/Intake/IntakeService+Execution.swift`. Delete `SwarmPause` and `swarmPausedUnasked`. `ExecutionRead` gains `swarm` and `needTasks`.
- Modify: `Sources/FlightDeck/Intake/IntakeService.swift`. The closure at :1545 becomes `swarmView`. `needsAttention` at :805 uses `displayStatus(i).needsAttention(now: now())`.
- Modify: `Sources/FlightDeck/Intake/FlightControlSidebarStatus.swift:93` (released reasons)
- Modify: `Sources/FlightDeck/SessionStore.swift:3136-3139` (wiring)
- Test: `Tests/FlightDeckTests/IntakeExecutionStatusTests.swift`, `SwarmReconcilerTests.swift`

**Interfaces:**
- Consumes: `IntakeSwarmView`, `HolderHealth` (Task 10), `ReconcilerTimers` (Task 9).
- Produces:
  ```swift
  // SwarmReconciler
  func view(intake: UUID) -> IntakeSwarmView?   // nil before the first pass that saw the intake's project graph
  // IntakeService
  var swarmView: (UUID) -> IntakeSwarmView? = { _ in nil }
  var needTasks: (String) -> Set<String> = { _ in [] }   // project → open dependents of unmet needs (SwarmService.needBlockers values)
  ```
- **`view(intake:)`, built in each pass from the plan, the intake's live record and `service.host`:**
  - `pause`: `.byHand` when paused with no banner, or when the newest record is stopped
    `.byHand`. `.system(banner, systemPausedSince)` when paused with a banner.
  - `active`: tasks of working agents whose `HolderHealth` is `.live`, plus `in_progress`
    members whose assignee is a live tab in the project (`host.flywheelAgents(inProject:)`).
  - `stalled`: tasks of working agents classified `.stalled`, plus `in_progress` members whose
    assignee has no live tab, once `orphanSince` is ≥ 600 s old. Tasks in hand-off are excluded.
  - `starting` comes from the why `.starting`.
  - `runnable` is `plan.waitingOn[intake] == nil`.
  - The two dates come from the timers.
- **Sidebar reasons for a released intake:**
  - blocked: `"a task is blocked"`;
  - waitingOnYou: `"answer its needs"`;
  - stalled: `"an agent stopped making progress"`;
  - unstaffed: `"no agent took its ready work"`;
  - waiting: `"waiting on a gate for a day"`;
  - paused (system): `"its swarm paused itself, resume it"`.

- [ ] **Step 1: Write failing tests.**
  - `testAnIntakeReadsItsOwnSwarmNotTheProjects`: two released intakes in one project.
    `swarmView` gives A `.byHand` and B `active: ["fd-2"]`. Assert
    `displayStatus(A).execution == .paused` and `displayStatus(B).execution == .executing`.
    This replaces `testASwarmThatPausedItselfPausesTheIntakeAndNeedsYou`.
  - `testASystemPauseNeedsYouAfter30Minutes`: with `now` injected, `needsAttention(A)` is false
    at `since + 1_799` and true at `since + 1_800`.
  - `testUnstaffedNeedsYou`: a view with `unstaffedSince: now − 300` gives
    `needsAttention == true`.
  - `SwarmReconcilerTests.testAViewMarksAStalledHolder`: a working agent with
    `host.existing` empty gives `view(intake: A)?.stalled == ["a1"]`.
  - `SwarmReconcilerTests.testAnOrphanClaimStallsAfterTenMinutes`: `a1` is in progress for
    `"GhostTab"`, which has no live tab. The view's `stalled` is empty at `+599` and `["a1"]`
    at `+600`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=IntakeExecutionStatusTests,SwarmReconcilerTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run again.** Also run `rg -n 'swarmPausedUnasked|SwarmPause\b' Sources`. Expected:
  PASS, and rg prints nothing.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeck/FlightControl/Swarm/SwarmReconciler.swift Sources/FlightDeck/Intake/IntakeService+Execution.swift Sources/FlightDeck/Intake/IntakeService.swift Sources/FlightDeck/Intake/FlightControlSidebarStatus.swift Sources/FlightDeck/SessionStore.swift Tests/FlightDeckTests/IntakeExecutionStatusTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmReconcilerTests.swift`
  then `git commit -m "feat(fc): each intake's state reads its own swarm and attention SLAs"`.

### Task 12: Wire: project.swarms, swarm ids on commands, legacy summary

**Files:**
- Modify (FleetKit):
  - `SwarmWireTypes.swift` (`WireSwarm`)
  - `PhoneLogs.swift:186-226` (capability)
  - `FleetEvent.swift:30, :139, :149`
  - `WireCoding.swift:12, :148-175`
  - `SnapshotApplication.swift:31`
  - `FleetReplay.swift:140`
  - `Wire.swift:35` (`WireProject.swarms`)
  - `Frames.swift:450-465, :771-784, :1056-1066` (commands)
- Modify (FlightDeck):
  - `FlightControl/Swarm/SwarmWire.swift`
  - `FlightControl/Swarm/SwarmAnnotations.swift` (`projectSummary`)
  - `SessionStore.swift:3312-3327` (`swarmSummaries`)
  - `Fleet/FleetProjection.swift:40`
  - `Fleet/FleetService.swift:727-733` (`requiredCapability`) and `:1974-1986`
  - `Fleet/ControlScope.swift:137, :220`
- Test: `Tests/FleetKitTests/SwarmsWireTests.swift` (new), `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmWireEmissionTests.swift`, `Tests/FlightDeckTests/FleetServiceTests.swift`

**Interfaces:**
- Produces:
  ```swift
  // WireSwarm (all optional, init params default nil)
  public var id: UUID?; public var intake: UUID?; public var lane: String?   // "main" or the branch name
  public static let swarms = "swarms"                                         // FleetCapability; added to `supported`
  case projectSwarms(project: UUID, swarms: [WireSwarm])                      // FleetEvent, tag "project.swarms"
  public var swarms: [WireSwarm]?                                             // WireProject
  case swarmPause(project: UUID, swarm: UUID? = nil)                          // FleetCommand; likewise swarmResume, swarmStop; "swarm" encodeIfPresent
  // FlightDeck
  static func projectSummary(_ headers: [(record: SwarmRecord, header: SwarmHeaderSummary)]) -> String
      // one → header.text; several → "\(n) swarms · \(Σ activeCount)/\(Σ cap) agents"
  static func legacy(_ swarms: [WireSwarm], summary: String) -> WireSwarm?
      // nil when empty; one → it; several → state running>paused>idle>draining, summary, first banner, agents concatenated, meters deduped by (pool, accountName), waiting summed, ETA fields nil
  static func changes(from old: [UUID: [WireSwarm]], to new: [UUID: [WireSwarm]], legacy: [UUID: WireSwarm?]) -> [FleetEvent]
      // per changed project: .projectSwarms then .projectSwarm(legacy), sorted by uuid string
  private(set) var swarmSummaries: [Repo.ID: [WireSwarm]]                    // SessionStore; live records, createdAt order
  ```
- **FleetService:** `.swarmPause(project, swarm?)` with an id pauses that swarm, or answers
  `no_swarm` when it is not in that project. Without an id it uses `pause(project:)`. Resume
  and stop work the same way. `FleetProjection` sets `swarms: list` and
  `swarm: legacy(list, summary:)`.

- [ ] **Step 1: Write failing tests.**
  - `SwarmsWireTests`:
    - `testProjectSwarmsRoundTrips`: the JSON contains `"t":"project.swarms"`.
    - `testAWireSwarmFromAnOlderMacDecodes`: no `id`, `intake` or `lane` decodes to nils.
    - `testASwarmPauseWithoutASwarmIdIsTheProjectForm`: `{"op":"swarm.pause","project":"<p>"}`
      decodes to `.swarmPause(project: p, swarm: nil)`.
    - `testASwarmIdRoundTrips`.
    - `testSnapshotFoldAppliesProjectSwarms`.
    - `testReplayKeepsOnlyTheLastProjectSwarms`.
    - `testSupportedCapabilitiesIncludeSwarms`.
  - `SwarmWireEmissionTests`:
    - `testTwoSwarmsEmitProjectSwarmsAndALegacySummary`: the legacy summary is
      `"2 swarms · 3/5 agents"` and its agents number 2.
    - `testAnOldPeerGetsOnlyProjectSwarm`: `FleetService.requiredCapability(for: .projectSwarms(…)) == "swarms"`.
      `FleetService.deliverable([projectSwarms, projectSwarm frames], caps: ["swarm"])` keeps
      only the `projectSwarm` frame.
  - `FleetServiceTests`:
    - `testASwarmPauseWithAnIdPausesOnlyThatSwarm`.
    - `testASwarmPauseWithoutAnIdPausesEverySwarm`.
    - `testASwarmIdFromAnotherProjectIsRefused` (`code == "no_swarm"`).
- [ ] **Step 2: Run** `FD_TEST_FILTER=SwarmsWireTests,SwarmControlWireTests ./scripts/test-logic.sh` and
  `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmWireEmissionTests,SwarmWireTests,FleetServiceTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.** Run `fdindex impact` on `Frames.swift`, `WireCoding.swift` and
  `FleetService.swift` first. Update every pattern match on the three changed command cases.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/FleetKit/SwarmWireTypes.swift Sources/FleetKit/PhoneLogs.swift Sources/FleetKit/FleetEvent.swift Sources/FleetKit/WireCoding.swift Sources/FleetKit/SnapshotApplication.swift Sources/FleetKit/FleetReplay.swift Sources/FleetKit/Wire.swift Sources/FleetKit/Frames.swift Sources/FlightDeck/FlightControl/Swarm/SwarmWire.swift Sources/FlightDeck/FlightControl/Swarm/SwarmAnnotations.swift Sources/FlightDeck/SessionStore.swift Sources/FlightDeck/Fleet/FleetProjection.swift Sources/FlightDeck/Fleet/FleetService.swift Sources/FlightDeck/Fleet/ControlScope.swift Tests/FleetKitTests/SwarmsWireTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmWireEmissionTests.swift Tests/FlightDeckTests/FleetServiceTests.swift`
  then `git commit -m "feat(fc): project.swarms wire event, swarm ids on swarm commands, legacy summary"`.

### Task 13: CLI: `swarm ls|why|pause|resume|stop [--intake <id>]`

**Files:**
- Modify: `Sources/FlightDeckCLI/SwarmStartCommand.swift`, `CLIArguments.swift:94, :104`, `CLIRunner.swift:392, :804-827`, `IntakeCommands.swift:76-82`, `CLIHelp.swift:918-970, :1220`
- Modify: `Sources/FleetKit/TimelineFrames.swift:300, :352, :453, :573` (request), `Sources/FleetKit/Frames.swift:1364-1393, :1577, :1756` (reply), `Sources/FleetKit/SwarmControlWire.swift`
- Modify: `Sources/FlightDeck/Fleet/FleetService.swift:1232` (answer `swarm.why`), `Fleet/ControlScope.swift:238, :279`, `FleetKit/FleetSocketServer.swift:1110`, `FleetKit/FleetConnector.swift:1071`
- Test: `Tests/FlightDeckTests/SwarmStartCLITests.swift`, `Tests/FleetKitTests/SwarmControlWireTests.swift`

**Interfaces:**
- Consumes: `SwarmReconciler.why` (Task 9), `WireSwarm.id/intake/lane` (Task 12).
- Produces:
  ```swift
  public struct WireSwarmWhy: Codable, Equatable, Sendable { public var task: String; public var reason: String; public var intake: UUID?; public var swarm: UUID? }
  case swarmWhy(project: UUID, task: String)          // FleetRequest, op "swarm.why"
  case swarmWhy(cid: Int, WireSwarmWhy)               // ServerFrame reply
  // SwarmStartCommand
  case ls(project: String?); case why(project: String, task: String)
  case stop(project: String, intake: String?)
  // CLICommand
  case swarmControl(project: String, intake: String?, pause: Bool)
  ```
- **`swarm ls`:** one row per swarm, `<project>  <intake title | ready tasks>  <state>  <summary>  lane <lane ?? main>  <id first 8>`.
  `--json` prints `[{project, swarm}]`. The rows come from `hooks.fleet().projects[].swarms`.
- **`--intake <id>`:** resolved through `CLIIntakeResolver`. The command then sends that
  intake's swarm id. When the intake has no swarm, it fails with code `no_swarm` and the
  message `"<intake> has no swarm."`.

- [ ] **Step 1: Write failing tests.**
  ```swift
  XCTAssertEqual(try CLIArguments.parse(["swarm","pause","proj","--intake","hist"]), .swarmControl(project: "proj", intake: "hist", pause: true))
  XCTAssertEqual(try CLIArguments.parse(["swarm","why","proj","fd-1"]), .swarm(.why(project: "proj", task: "fd-1")))
  XCTAssertEqual(try CLIArguments.parse(["swarm","ls"]), .swarm(.ls(project: nil)))
  XCTAssertEqual(SwarmStartCommand.why(project: "p", task: "fd-1").wire(project: id, intake: nil), .request(.swarmWhy(project: id, task: "fd-1")))
  // testLsPrintsOneRowPerSwarm: two swarms → exactly two lines in the format above
  // testPauseWithAnIntakeSendsThatSwarmsId: the fake transport receives .swarmPause(project: p, swarm: s)
  // SwarmControlWireTests.testSwarmWhyRoundTrips (request and reply)
  ```
- [ ] **Step 2: Run** `FD_TEST_FILTER=SwarmControlWireTests ./scripts/test-logic.sh` and
  `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmStartCLITests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Add help pages `swarm ls` and `swarm why`, and add
  `[--intake <id>]` to the pause, resume and stop pages. The family summary becomes
  `"list, start, stop, pause and resume a project's swarms, and say why a task is not running"`.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeckCLI/SwarmStartCommand.swift Sources/FlightDeckCLI/CLIArguments.swift Sources/FlightDeckCLI/CLIRunner.swift Sources/FlightDeckCLI/IntakeCommands.swift Sources/FlightDeckCLI/CLIHelp.swift Sources/FleetKit/TimelineFrames.swift Sources/FleetKit/Frames.swift Sources/FleetKit/SwarmControlWire.swift Sources/FleetKit/FleetSocketServer.swift Sources/FleetKit/FleetConnector.swift Sources/FlightDeck/Fleet/FleetService.swift Sources/FlightDeck/Fleet/ControlScope.swift Tests/FlightDeckTests/SwarmStartCLITests.swift Tests/FleetKitTests/SwarmControlWireTests.swift`
  then `git commit -m "feat(fc): flightdeck swarm ls, why and --intake"`.

### Task 14: Mac surfaces show each intake's own swarm

**Files:**
- Modify: `Sources/FlightDeck/Intake/IntakeSwarmSlot.swift`, `Sources/FlightDeck/Intake/IntakeDetailView.swift:401`
- Modify: `Sources/FlightDeck/ProjectHeaderRow.swift:163, :279-336, :382-390`
- Modify: `Sources/FlightDeck/FlightControl/Swarm/LaunchSheet.swift:139-154`
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmAnnotations.swift:100-115, :258-276`
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift` (delete the `record(forProject:)` shim)
- Test: `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmHeaderTests.swift`, `SwarmWireStartTests.swift` (the launch sheet)

**Interfaces:**
- Consumes: `projectSummary` (Task 12), the swarm-id service API (Task 5).
- Produces:
  ```swift
  struct IntakeSwarmSlot: View { let swarm: SwarmService?; let project: String; let intake: UUID; let tasks: [String]; let onRunTasks: (([String]) -> Void)? }
  func meterPools(swarm: UUID, ledger: CapacityLedger, now: Date) -> [PoolMeterModel]
  func meters(swarm: UUID) -> [SwarmMeterRow]
  // LaunchSheetModel.existing → service.liveRecord(project: request.project, intake: request.filter.intakeID)
  ```
- **The intake slot** shows only `liveRecord(project:intake:)`. Its controls act on that
  swarm's id. "Run Tasks…" shows whenever this intake has no live swarm.
- **The header** uses `projectSummary`.
  - With one live swarm, the menu labels stay as they are and act on its id.
  - With several, the labels are "Pause All Swarms", "Resume All Swarms", "Drain All Swarms"
    and "Stop All Swarms", using the project forms.
  - The popover lists one `SwarmPopover` per live record, headed by the intake's title or
    "Ready tasks".

- [ ] **Step 1: Write failing tests.**
  - `testTwoSwarmsSumInTheProjectHeader`: active 3 of cap 5 and active 4 of cap 7 give
    `"2 swarms · 7/12 agents"`.
  - `testOneSwarmKeepsItsOwnHeader`: equals `SwarmAnnotations.header(record, contested: 0).text`.
  - `testTheSheetForIntakeBIsNotBlockedByIntakeAsSwarm`: with `A` running, a sheet for
    `.intake(B, …)` has `existing == nil`. The `.intake(A, …)` sheet has `existing?.id == a`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmHeaderTests,SwarmWireStartTests,SwarmAnnotationTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Verify.**
  - Run the step 2 filter. Expected: PASS.
  - `rg -n 'record\(forProject|summary\(forProject|meters\(forProject|meterPools\(forProject' Sources`
    prints nothing.
  - Run `./scripts/test-ui-flight-control.sh`. It runs SwarmUITests on the UI-test Mac and never
    on this screen. Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeck/Intake/IntakeSwarmSlot.swift Sources/FlightDeck/Intake/IntakeDetailView.swift Sources/FlightDeck/ProjectHeaderRow.swift Sources/FlightDeck/FlightControl/Swarm/LaunchSheet.swift Sources/FlightDeck/FlightControl/Swarm/SwarmAnnotations.swift Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmHeaderTests.swift Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmWireStartTests.swift`
  then `git commit -m "feat(fc): intake card and project header show per-intake swarms"`.

### Task 15: Phone: a card per swarm, pause by swarm id, new state glyphs

**Files:**
- Modify: `Sources/FlightDeckMobile/FleetListScreen.swift:70-80, :392`, `FleetModel.swift:884-922`, `SwarmStyle.swift:8-15`, `SwarmCard.swift`, `IntakeStyle.swift:45-60`
- Test: `Tests/FlightDeckMobileTests/FleetListScreenTests.swift`, `FleetModelTests.swift`, `IntakeStyleTests.swift`

**Interfaces:**
- Consumes: `WireProject.swarms`, `WireSwarm.id/intake`, `FleetCommand.swarmPause(project:swarm:)` (Task 12).
- Produces:
  ```swift
  static func swarmCards(_ project: WireProject) -> (unattached: [WireSwarm], byIntake: [UUID: WireSwarm])  // FleetListScreen
      // swarms nil (older Mac) → (project.swarm.map { [$0] } ?? [], [:])
  func setSwarmPaused(_ paused: Bool, project: UUID, swarm: UUID?)   // FleetModel; in-flight keyed by swarm ?? project
  // SwarmCard gains `title: String?` ("Ready tasks" for a swarm with no intake)
  // SwarmStyle.canPause: running, draining, idle; SwarmStyle.agent(for:in:) searches every swarm
  ```
- **Glyphs:**
  - `starting`: `airplane`, `.live`;
  - `unstaffed`: `exclamationmark`, `.attention`;
  - `stalled`: `exclamationmark.triangle.fill`, `.attention`;
  - `waitingOnYou`: `person.fill.questionmark`, `.attention`;
  - `waiting`: unchanged (`hourglass`, `.quiet`).

- [ ] **Step 1: Write failing tests.**
  - `testSwarmCardsAttachToTheirIntakes`: `swarms = [A(intake: a), R(intake: nil)]` gives
    `byIntake[a]?.id == A.id` and `unattached.map(\.id) == [R.id]`.
  - `testAnOlderMacsSingleSwarmIsUnattached`.
  - `testPausingOneSwarmSendsItsId`: the sender gets `.swarmPause(project: p, swarm: s)`.
  - `testInFlightIsPerSwarm`: while A's pause is pending, `setSwarmPaused` on B still sends.
  - `testNewExecutionGlyphs`: `"unstaffed"`, `"stalled"` and `"waitingOnYou"` give
    `.attention`, and `"starting"` gives `.live`.
- [ ] **Step 2: Run** `FD_IOS_ONLY=FleetListScreenTests,FleetModelTests,IntakeStyleTests scripts/test-ios.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.** Each intake row is followed by its swarm card. Unattached cards sit
  at the top of the section.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.**
  `git add Sources/FlightDeckMobile/FleetListScreen.swift Sources/FlightDeckMobile/FleetModel.swift Sources/FlightDeckMobile/SwarmStyle.swift Sources/FlightDeckMobile/SwarmCard.swift Sources/FlightDeckMobile/IntakeStyle.swift Tests/FlightDeckMobileTests/FleetListScreenTests.swift Tests/FlightDeckMobileTests/FleetModelTests.swift Tests/FlightDeckMobileTests/IntakeStyleTests.swift`
  then `git commit -m "feat(phone): per-intake swarm cards and new intake state glyphs"`.

### Task 16: Stranding replay, Unstaffed proof, full gates

**Files:**
- Create: `Tests/FlightDeckTests/FlightControlL3/Integration/SwarmStrandingReplayTests.swift`

- [ ] **Step 1: Write the tests.** Both use `ReconcilerRig` (Task 9).
  ```swift
  func testTheStrandingReplay() async throws {
      // A released t0: a1 → g1 (deferred, "Outside sign-off"). B released t0+60: b1 ready. backend.ready = [b1].
      await rig.reconciler.pass(); await rig.service.settle()
      XCTAssertNil(rig.service.liveRecord(project: p, intake: A))
      XCTAssertEqual(rig.reconciler.plans[p]?.waitingOn[A], ["Outside sign-off"])
      XCTAssertEqual(rig.status(A).execution, .waiting); XCTAssertEqual(rig.status(A).execution?.word, "Waiting on gate")
      let b = try XCTUnwrap(rig.service.liveRecord(project: p, intake: B))
      XCTAssertEqual(b.intake, B); XCTAssertEqual(b.lane, .main); XCTAssertEqual(rig.backend.claims.map(\.task), ["b1"])
      // the gate closes
      rig.closeTask("g1"); rig.backend.ready = [a1]
      let before = rig.reconciler.passCount
      rig.now += 20; rig.reconciler.clockTick(); await rig.reconciler.settle(); await rig.service.settle()
      XCTAssertEqual(rig.reconciler.passCount, before + 1, "within one reconciler tick")
      let a = try XCTUnwrap(rig.service.liveRecord(project: p, intake: A))
      XCTAssertNotEqual(a.id, b.id)
      XCTAssertEqual(rig.backend.claims.map(\.task), ["b1", "a1"])
      XCTAssertEqual(rig.service.record(id: b.id)?.state, .running)
  }
  func testARefusedStaffingShowsUnstaffedWithinFiveMinutesAndNeverExecuting() async {
      // service.dependencies = nil → launch refuses "not_ready"; A has a1 ready.
      for step in 0...15 { rig.now = t0 + Double(step * 20); rig.reconciler.clockTick(); await rig.reconciler.settle()
          XCTAssertNotEqual(rig.status(A).execution, .executing) }
      XCTAssertEqual(rig.reconciler.why(task: "a1", project: p).line, "no swarm: not_ready")
      rig.now = t0 + 299; XCTAssertEqual(rig.status(A).execution, .starting)
      rig.now = t0 + 300; XCTAssertEqual(rig.status(A).execution, .unstaffed); XCTAssertTrue(rig.status(A).needsAttention(now: rig.now))
  }
  ```
  - `rig.status(_:)` is `IntakeDisplayStatus.derive` called with
    `swarm: reconciler.view(intake:)` and `now: rig.now`.
  - `rig.closeTask` sets the graph bead's status to `closed`.
  - `reconciler.settle()` waits for a pass in flight. Add it to `SwarmReconciler` here if
    Task 9 did not.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmStrandingReplayTests ./scripts/test-unit.sh`.
  Expected: PASS. If it fails, fix the owning task's code, not this test.
- [ ] **Step 3: Full gates.**
  - `./scripts/test-logic.sh` (full logic lane). Expected: PASS.
  - `FD_TEST_LOCAL=1 ./scripts/test-unit.sh`: the full unit suite, which runs the logic lane
    first and includes `TerminologyGuardTests`. Expected: PASS.
  - `scripts/test-ios.sh` (full phone suite). Expected: PASS.
  - `rg -n 'staffRelease|record\(forProject|admit\(project|swarmPausedUnasked' Sources Tests`
    prints nothing.
  - The leak hook passes on `git diff master` and on `git log master..HEAD --format=%B`, and
    `git log master..HEAD --format=%B | rg -i 'co-authored-by'` prints nothing.
- [ ] **Step 4: Commit.**
  `git add Tests/FlightDeckTests/FlightControlL3/Integration/SwarmStrandingReplayTests.swift`
  (and `Sources/FlightDeck/FlightControl/Swarm/SwarmReconciler.swift` if `settle()` was added),
  then `git commit -m "test(fc): replay the 2026-12-06 stranding and prove Unstaffed shows"`.

---

## Deferred from Phase 1 (by design)

- **Lock leases** (nudge at 15 min, reclaim at 60 min, release grace): these are Phase 2.
  Phase 1 shows Stalled from activity signals (`HolderHealth`, orphan claims). It does not
  reclaim.
- **Landing state, branch lanes and the "ready means visible in this checkout" rule:** Phase 3.
  Every Phase 1 swarm is on main, so the visibility rule always holds.
- **The optional project cap** across swarms: the spec marks it optional, and no setting
  surface exists for it. Account pools stay shared through the allocator.
- **A Run Ready Tasks (`.allReady`) swarm** can still try to claim an intake's ready task. br's
  atomic claim prevents double work. Excluding intake members from it needs a filter shape
  change.
