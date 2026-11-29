# Flight Control Human Needs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Human requirements (credentials, infra, access, approvals, outbound messages and
sign-offs) are declared and audited during planning. They are written as deferred "need
beads" that block their tasks, and resolved from a Needs inspector. A swarm agent that hits one
mid-run files it and frees its slot.

**Architecture:**
- **Model:** a `Need` payload is added to `NewBead`. It is carried through the change set and
  `ReviewAmendments`, written by `BeadWriter` as a `deferred` bead with an `fd-need` block in its
  description, and read back from the live graph.
- **Probes:** probes run through a login shell under each candidate account's session
  environment.
- **Swarm:** a new `.need` output signal is acted on when the turn ends. The controller files or
  links the need bead, gives the task back and retires the agent.

**Tech Stack:** Swift, SwiftUI (macOS), XCTest, `br` (beads_rust) CLI.

**Spec:** `docs/superpowers/specs/2026-11-29-flight-control-human-needs-design.md`

## Global Constraints

- **Need beads:** type `task`, labels `need` and `need:<kind>`, status `deferred` while unmet.
  - Kinds: `credential, infra, access, approval, outbound, signoff`.
  - Sources: `declared, inferred, blocked`.
- **The `fd-need` block:** a fenced block in the description holding JSON
  `{kind, source, evidence?, probe?, any_of?}`. `evidence` is required for `inferred` and `blocked`.
- **Probe forms:** `{"env": NAME}` (set and non-empty; the value is never read back or shown) and
  `{"command": "...", "timeout_s": N}` (exit 0 means met).
  - `approval`, `outbound` and `signoff` have no probe.
  - `any_of` is met when any one alternative passes.
- **Probe scope:**
  - A probe must pass on every account that could be leased for the needs' tasks.
  - It runs only on the maintainer's click (Mark met or Check again), never on a timer.
  - A command probe's full text is shown before its first run.
- **Shared needs:** one need, many dependent tasks. Duplicates are merged.
- **Mid-run blocks:** only the need form (`BLOCKED: need <kind>: <what>`, or `fd-blocked` with
  `need`) frees the slot. A plain `BLOCKED:` question keeps today's blocker-card path.
- **Repo rules:**
  - Logic tests run on this Mac: `FD_TEST_FILTER=<Class>[/testX] ./scripts/test-logic.sh`.
  - App-hosted tests: `FD_TEST_LOCAL=1 FD_TEST_FILTER=<Class> ./scripts/test-unit.sh`.
  - Never launch a bundle from DerivedData. Run `./scripts/test-menu-bar.sh` after the menu change.
  - The checkout is shared: never stash or revert other sessions' work, and commit only your own
    files.

## Review Focus

1. **A probe command that hangs or floods output:** it is killed at `timeout_s` (default 30,
   max 120), and output is capped and redacted. Test in Task 6.
2. **An agent that emits a need marker and keeps talking in the same turn:** the `.spoke` clear
   wins and nothing is filed. Test in Task 9/10.
3. **The same need filed twice from two blocked agents:** the second links to the open need
   with the equal probe instead of creating a new bead. Test in Task 10.
4. **A need with no dependent tasks (orphaned by a drop or a model slip):** it still shows in the
   queue, marked "blocks nothing", and is never silently discarded. Test in Task 5.
5. **`br close` failing after a passing probe:** the need stays unmet, the error is shown, and no
   task is unblocked. Test in Task 7.

---

### Task 1: Need model and the `fd-need` codec

**Files:**
- Create: `Sources/IntakeKit/Needs/Need.swift`
- Create: `Sources/IntakeKit/Needs/NeedBlock.swift`
- Test: `Tests/IntakeKitTests/Needs/NeedBlockTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum NeedKind: String, Codable, Sendable, CaseIterable { case credential, infra, access, approval, outbound, signoff
      public var takesProbe: Bool }                     // false for approval/outbound/signoff
  public enum NeedSource: String, Codable, Sendable { case declared, inferred, blocked }
  public enum NeedProbe: Codable, Equatable, Sendable { case env(String); case command(String, timeoutSeconds: Int) }
  public struct NeedAlternative: Codable, Equatable, Sendable { public var label: String; public var probe: NeedProbe? }
  public struct NeedResolution: Codable, Equatable, Sendable { public var reason: String; public var at: Date }
  public struct Need: Codable, Equatable, Sendable {
      public var kind: NeedKind; public var source: NeedSource; public var evidence: String?
      public var probe: NeedProbe?; public var anyOf: [NeedAlternative]?   // wire key "any_of"
      public var met: NeedResolution?                                       // pre-release Mark met only
      public var labels: [String] { ["need", "need:\(kind.rawValue)"] } }
  public enum NeedBlock {
      public static let fenceInfo = "fd-need"
      public static func appending(_ need: Need, to description: String) -> String
      public static func parse(in description: String) -> Need?   // first fence that decodes
      public static func stripping(from description: String) -> String }
  ```
- `NeedProbe` wire: `{"env":"X"}` or `{"command":"…","timeout_s":30}`. `timeout_s` is clamped to
  1...120 on decode.

- [ ] **Step 1: Write failing tests.** `testRoundTripsThroughDescription`: appending and then
  parsing returns an equal `Need` for a need with `any_of` of two env probes.
  `testProbeWireShapes`: decoding `{"command":"aws ec2 describe-instances","timeout_s":500}`
  gives `.command(_, timeoutSeconds: 120)`. `testInferredWithoutEvidenceIsRejected`: `parse`
  returns nil for `{"kind":"credential","source":"inferred"}`. `testProbeOnSignoffIsDropped`:
  parsing a signoff with a probe returns `probe == nil`. `testStrippingLeavesProse`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=NeedBlockTests ./scripts/test-logic.sh`. Expected: FAIL
  (the types are not defined).
- [ ] **Step 3: Implement both files.** Model the fence scan on `BlockerForm.parse(in:)`
  (`Sources/IntakeKit/FlightControl/Swarm/BlockerForm.swift:21`). Encode with `IntakeJSON`
  sorted keys.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): Need model and fd-need block`.

### Task 2: The change set carries needs

**Files:**
- Modify: `Sources/IntakeKit/ChangeSet.swift:86` (NewBead), `:140-227` (ChangeOp coding)
- Modify: `Sources/IntakeKit/Triage.swift:32` (`Triage.op` strict schema)
- Modify: `Tests/IntakeKitTests/Intake/Fixtures/Intake/changeset-all-ops.json`
- Test: `Tests/IntakeKitTests/Intake/ChangeSetCodingTests.swift`, `RoundPromptsTests.swift`

**Interfaces:**
- Consumes: `Need` (Task 1).
- Produces: `NewBead.need: Need?` (default nil). `NewBead.isNeed: Bool`. A `need` wire key on
  `createTask`, encoded only if present, so old bytes stay the same.

- [ ] **Step 1: Write failing tests.**
  - `testNeedRoundTrips`: a `createTask` with `need` survives decode and encode.
  - `testOldBytesUnchanged`: the existing fixture encodes byte-identical.
  - In `RoundPromptsTests`: `assertStrict(try parse(RoundSchemas.changeSet))` and
    `assertStrict(try parse(RoundSchemas.patch))` still pass. The `op` schema's `required`
    includes `"need"`, and its property type is `["object","null"]`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=ChangeSetCodingTests,RoundPromptsTests ./scripts/test-logic.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.**
  - Add the field and coding key.
  - In `Triage.op`, add `need` to `required` and `properties`. Its strict object holds
    `kind`, `source`, `evidence`, `probe` and `any_of`, and every optional is `[T,"null"]`.
  - `probe` is an object with `env` and `command` (both nullable) and a nullable `timeout_s`.
  - `met` is not in the model schema: models never set it.
  - In `ChangeSetPatch.apply` (`ChangeSetPatch.swift:83-101`), a replaced createBead whose
    `need.met` is nil keeps the old `met`.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): change set carries need payloads`.

### Task 3: Release writes need beads

**Files:**
- Modify: `Sources/IntakeKit/ApplyPlanner.swift:3` (ApplyStep), `:14-66` (plan)
- Modify: `Sources/FlightDeck/Intake/BeadWriter.swift:48-167`
- Test: `Tests/IntakeKitTests/Intake/ApplyPlannerTests.swift`, `Tests/FlightDeckTests/Intake/BeadWriterTests.swift`

**Interfaces:**
- Consumes: `NewBead.need`, `NeedBlock.appending`.
- Produces: `ApplyStep.close(id: BeadRef, reason: String)`. Steps are ordered
  `creates + edges + edits + reopens + closes + held`.

- [ ] **Step 1: Write failing tests.**
  - `ApplyPlannerTests.testMetNeedClosesAfterEdges`: a need with `met` yields `.close(.new(t), reason)`
    after its `.depend` steps.
  - `BeadWriterTests.testNeedCreateArgs`: the argv for an unmet need contains `--status`,
    `deferred` and `-l` with `need,need:credential` (merged with the bead's own labels, no
    duplicates). `--description` ends with the `fd-need` fence. There is no `--agent-context`.
  - `testCloseStep`: the call is `["br","close","b9","--reason","probe passed: …","--actor",…]`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=ApplyPlannerTests ./scripts/test-logic.sh` and
  `FD_TEST_LOCAL=1 FD_TEST_FILTER=BeadWriterTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.**
  - `BeadWriter` adds `--status deferred` for any need, closed or not. A met need is closed by
    its step, so its edges are written first.
  - Need beads get no routing context: skip them in `encodeRouting` (`IntakeService.swift:2860-2893`).
  - Add a `describe` case for `.close`.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): release writes deferred need beads`.

### Task 4: Planner prompts declare and audit needs

**Files:**
- Modify: `Sources/IntakeKit/Triage.swift:222` (`changeSetRulesText`)
- Modify: `Sources/IntakeKit/RoundPrompts.swift:781` (polish), `:800` (freshEyes), `:820` (dedup)
- Test: `Tests/IntakeKitTests/Intake/RoundPromptsTests.swift`

**Interfaces:**
- Produces:
  - `Triage.needRulesText: String`, the declare rules, inside `changeSetRulesText`, so every
    change-set round gets it.
  - `RoundPrompts.needsAuditBlock: String`, appended to polish and freshEyes.
  - `RoundPrompts.needsMergeLine: String`, appended to dedup.

**Decision:** the audit is folded into polish and freshEyes. No new `Stage` is added, so the
roughly 15 switch sites stay untouched, and the audit runs even when `freshEyesAndDedup` is off.

- [ ] **Step 1: Write failing tests.**
  - `testEncodeCarriesNeedRules`: `RoundPrompts.encode(ctx, planFile:)` contains `"Declare each
    one as a need"` and `"split the task"`.
  - `testPolishAndFreshEyesCarryAudit`: both contain `"quote the task text"` and
    `"never needs: reading more code, running tests"`.
  - `testDedupMergesNeeds`: dedup contains `"merge needs that ask for the same input"`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=RoundPromptsTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Write the text.**
  - The declare rules are spec §2's three bullets. Needs are `createTask` with `need` set, and
    `addEdge from:<need> to:<task> kind:blocks`.
  - The audit text is spec §3's definition, its "never needs" list and its trigger phrases:
    owner lines naming a human role, `external-dependency`, real/live/deployed service, test API
    key, signs off/security review, in writing/sent to, instance types/regions,
    Business/Enterprise.
  - Inferred needs use `source: inferred` with `evidence` quoted verbatim.
  - Add `any_of` guidance for "X or Y" inputs.
  - Write all of it in plain imperative sentences, matching the surrounding prompt style.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): planner declares, audits and merges needs`.

### Task 5: Needs in the task set and the live graph

**Files:**
- Create: `Sources/IntakeKit/Needs/NeedQueue.swift`
- Modify: `Sources/IntakeKit/Tasks/TaskSet.swift:25` (Node gains `need: Need?`)
- Modify: `Sources/IntakeKit/GraphSnapshot.swift:3,52` (BeadSnapshot and ListEnvelope.Issue gain `description: String?`)
- Modify: `Sources/FlightDeck/Intake/ReleasedTaskWatcher.swift:157` (publish the edges that touch watched ids)
- Test: `Tests/IntakeKitTests/Needs/NeedQueueTests.swift`, `Tests/IntakeKitTests/Tasks/TaskSetTests.swift`

**Interfaces:**
- Consumes: `NeedBlock.parse`, `TaskSet.Node`, `GraphSnapshot`.
- Produces:
  ```swift
  public struct NeedItem: Equatable, Identifiable, Sendable {
      public var id: String              // "new:<tempId>" or bead id
      public var opIndex: Int?; public var title: String; public var need: Need
      public var isMet: Bool; public var closeReason: String?
      public var blocks: [String]        // dependent task ids
      public var unclaimedBlocked: Int }
  public enum NeedQueue {
      public static func items(tasks: TaskSet, live: GraphSnapshot?) -> [NeedItem]  // sorted unclaimedBlocked desc, then title
      public static func unmetCount(_ items: [NeedItem]) -> Int }
  ```
  `ReleasedTaskWatcher` also publishes `@Published private(set) var liveEdges: Set<DepEdge>`.

- [ ] **Step 1: Write failing tests.**
  - `testPreReleaseNeedsFromChangeSet`: two tasks share one need. The item's `blocks` holds
    both, and `unclaimedBlocked == 2`.
  - `testLiveNeedsFromGraph`: a deferred bead with an `fd-need` description and two dependents
    gives `isMet == false`. A closed one gives `isMet == true` with its `closeReason`.
  - `testOrphanNeedStillListed`: a need with no edges yields an item with `blocks == []`
    (Review Focus 4).
  - `testDroppedNeedHidden`: a dropped need is not listed.
  - In `TaskSetTests`, need nodes are flagged and excluded from wave and ETA counting.
- [ ] **Step 2: Run** `FD_TEST_FILTER=NeedQueueTests,TaskSetTests ./scripts/test-logic.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.** `IntakeGraphReader` already runs `br list --all --json`, so add
  `description` decoding there.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): need queue from change set and live graph`.

### Task 6: Probe runner

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Needs/NeedProbeRunner.swift`
- Create: `Sources/FlightDeck/FlightControl/Needs/ProbeAccounts.swift`
- Modify: `Sources/FlightDeck/Infra/SecretRedaction.swift:8`
- Test: `Tests/FlightDeckTests/FlightControlL3/Needs/NeedProbeRunnerTests.swift`, `ProbeAccountsTests.swift`

**Interfaces:**
- Consumes: `NeedProbe`, `NeedAlternative`, `CapacityPool` (`PoolState.swift:9`),
  `AgentAccount` (`AgentAccount.swift:95`), `ExecutionBlockCodec.decode`,
  `PreferencesStore.sessionEnvironment(for:flywheel:inherited:)` (`PreferencesStore.swift:524`),
  `LoginShellPath`, `CommandRunner` (`processGroup: true`, `onSpawn`).
- Produces:
  ```swift
  struct ProbeAccounts { static func resolve(blocks: [ExecutionBlock?], pools: [CapacityPool], accounts: [AgentAccount]) -> [AgentAccount] }
  struct ProbeAccountResult: Equatable { let account: String; let passed: Bool; let output: String }  // output redacted, capped 4 KB
  struct ProbeOutcome: Equatable { let passed: Bool; let results: [ProbeAccountResult]; let at: Date
      var failingAccounts: [String] }
  @MainActor final class NeedProbeRunner {
      init(runner: any CommandRunner, environment: @escaping (AgentAccount) -> [String: String], now: @escaping () -> Date)
      func run(_ need: Need, accounts: [AgentAccount], cwd: URL) async -> ProbeOutcome? }  // nil when the need has no probe
  ```
- **Account scope.** It covers each block's pool. An unpinned block also covers every pool of
  the same agent, because the controller spills there (`SwarmController.swift:296`). A nil or
  undecodable block covers every pool of every agent. *(Plan call: the spec said "the pools
  those tasks' routing blocks resolve to"; spill widens that, and leaving it out would let a
  probe pass that the agent then fails.)*
- `.env(NAME)` runs `test -n "$NAME"` in the login shell, so the value never crosses the
  process boundary.
- `.command` runs `<login shell> -lc <cmd>`. A timeout sends `killpg` SIGTERM and then SIGKILL
  after 2 s, and the result is "timed out after Ns".
- `any_of` passes when some alternative passes on every account.

- [ ] **Step 1: Write failing tests** with a fake `CommandRunner`:
  - `testEnvProbeNamesMissingAccount`: two accounts, one of whose shells exits 1, gives
    `passed == false` and `failingAccounts == ["Field Team"]` (spec "Probe scope").
  - `testCommandTimesOut`: a fake that never returns past the timeout is killed, with
    output "timed out after 1s" (Review Focus 1).
  - `testOutputRedactedAndCapped`: `sk-ant-api03-…` and `sk-proj-…` become `[redacted]`, and
    output longer than 4 KB is truncated.
  - `testAnyOfPassesOnOneAlternative`.
  - `testNoProbeReturnsNil`.
  - `ProbeAccountsTests.testUnpinnedIncludesSpillPools` and `testPinnedOnlyOwnPool`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=NeedProbeRunnerTests,ProbeAccountsTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.** Add these patterns to `SecretRedaction`:
  `sk-[A-Za-z0-9_-]{20,}`, `gh[pousr]_[A-Za-z0-9]{30,}`, `AKIA[0-9A-Z]{16}`,
  `eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+`.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): probe runner across leasable accounts`.

### Task 7: Need actions

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Needs/NeedBeadWriter.swift`
- Create: `Sources/FlightDeck/Intake/IntakeService+Needs.swift`
- Modify: `Sources/IntakeKit/Tasks/ReviewAmendments.swift` (add `setNeedMet(at:resolution:)`)
- Test: `Tests/FlightDeckTests/FlightControlL3/Needs/NeedActionsTests.swift`, `Tests/IntakeKitTests/Tasks/ReviewAmendmentsTests.swift`

**Interfaces:**
- Consumes: `NeedItem`, `NeedProbeRunner`, `ProbeAccounts`, `ReviewAmendments.drop`,
  `FlywheelProcessRunner`.
- Produces:
  ```swift
  @MainActor final class NeedBeadWriter { init(runner: FlywheelProcessRunner, project: String)
      func close(_ id: String, reason: String) async throws
      func comment(_ id: String, _ text: String) async throws
      func moveEdges(from: String, to: String, dependents: [String]) async throws   // dep add to, dep remove from, then close from "merged into <to>"
  }
  extension IntakeService {
      enum NeedActionResult: Equatable { case met, probeFailed(ProbeOutcome), failed(String) }
      func markNeedMet(_ item: NeedItem, intake: UUID, note: String?) async -> NeedActionResult
      func checkNeed(_ item: NeedItem, intake: UUID) async -> ProbeOutcome?
      func markNeedNotNeeded(_ item: NeedItem, intake: UUID, reason: String) async -> NeedActionResult
      func mergeNeed(_ item: NeedItem, into target: NeedItem, intake: UUID) async -> NeedActionResult
      func addNeedNote(_ item: NeedItem, intake: UUID, note: String) async -> NeedActionResult
      private(set) var lastProbe: [String: ProbeOutcome]   // keyed by NeedItem.id, in-memory
  }
  ```
- **Before release** (the item id starts with `new:`):
  - **Mark met** sets `need.met` through `setNeedMet`.
  - **Not needed** calls `drop(opIndex)`.
  - **Merge** redirects edges through the patch's `redirect` and drops the source.
  - **Note** appends to the need's description.
- **After release:**
  - **Mark met** writes `br close` with the reason `"probe passed: <accounts>"` or
    `"met: <note>"`. It then comments on each dependent task: "Need <id> met: <reason>".
  - **Not needed** closes with `"not needed: <reason>"`.

- [ ] **Step 1: Write failing tests.**
  - `testMarkMetFailingProbeDoesNotClose`: there is no `br close` call, and the result is
    `.probeFailed`.
  - `testMarkMetCloseFailureLeavesNeedUnmet`: `br close` exits 1, so the result is `.failed`
    and no comments are written (Review Focus 5).
  - `testMarkMetCommentsDependents`.
  - `testPreReleaseMarkMetSetsResolution`.
  - `testNoProbeNeedClosesOnClick`.
  - `testMergeMovesEdges` checks the argv order: add, then remove, then close.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=NeedActionsTests ./scripts/test-unit.sh` and
  `FD_TEST_FILTER=ReviewAmendmentsTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Use `br dep remove <dependent> <dependency>`, which exists
  (`br dep --help` lists `remove`, alias `rm`).
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): mark met, not needed, merge and note`.

### Task 8: The Needs inspector

**Files:**
- Modify: `Sources/FlightDeck/Intake/Planning/DetailLayout.swift:38-70,196-216` (add `.needs`, title "Needs", symbol `exclamationmark.bubble`, shortcut "4", and `InspectorContent.needs`)
- Modify: `Sources/FlightDeck/Intake/Planning/InspectorMenu.swift:7` (`offers` is always true for `.needs`)
- Modify: `Sources/FlightDeck/Intake/Planning/DetailInspector.swift:123` (the segment label is `"Needs (n)"` when n > 0)
- Modify: `Sources/FlightDeck/Intake/IntakeDetailView.swift:1258-1312` (render the content, and also watch released tasks while Needs is shown)
- Create: `Sources/FlightDeck/Intake/Planning/Needs/NeedsInspector.swift`, `NeedRow.swift`
- Test: `Tests/FlightDeckTests/Intake/Planning/InspectorModesTests.swift` (logic), `NeedsInspectorRenderTests.swift` (render, `FD_NEEDS_RENDER_DIR`)

**Interfaces:**
- Consumes: `NeedQueue.items`, the Task 7 actions, `lastProbe`, and `taskFocus.focus = id` plus
  `showInspector(.task)` to jump to a task.
- Produces: `DetailLayout.InspectorMode.needs`, offered in every state including `.bead`
  presets and released intakes.
- Each row shows:
  - the kind icon and title
  - a source tag (Declared, Inferred or From a block)
  - "Blocks: <task chips>", or "Blocks nothing" when there are none
  - the evidence quote
  - the probe text (the full command, monospaced)
  - the last result: time, pass or fail, and failing accounts
- Row buttons: **Mark met**, **Check again** (only with a probe), **Not needed…** (asks for a
  reason), **Merge into…** (a menu of the other unmet needs) and **Add note…**.
- Met needs collapse into a "Met (n)" section.

- [ ] **Step 1: Write failing logic tests.**
  - `testNeedsModeOfferedEverywhere`: `inspectorModes(preset: .bead)` contains `.needs`, and so
    does the released state.
  - `testInspectorContentForNeeds`.
  - `testShortcutFour`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=InspectorModesTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement the mode and the views.**
- [ ] **Step 4: Run the logic tests and `./scripts/test-menu-bar.sh`.** Expected: PASS, with no
  menu removals.
- [ ] **Step 5: Render the inspector.** Run
  `FD_TEST_LOCAL=1 FD_TEST_FILTER=NeedsInspectorRenderTests FD_NEEDS_RENDER_DIR=<scratch> ./scripts/test-unit.sh`.
  It renders shaping with 3 needs (one inferred, one orphan) and released with 1 met and 2 unmet
  (one with a failing probe naming an account). Open the PNGs and check that every listed field
  is visible and nothing is clipped at the inspector's minimum width.
- [ ] **Step 6: Commit** with `feat(needs): Needs inspector`.

### Task 9: Swarm signals for the need form

**Files:**
- Modify: `Sources/IntakeKit/FlightControl/Swarm/TaskPrompt.swift:12-30`
- Modify: `Sources/IntakeKit/FlightControl/Swarm/BlockerForm.swift:8,70` (`RawForm` gains `need`, and `BlockerForm` gains `need: NeedSignal?`)
- Modify: `Sources/IntakeKit/FlightControl/Swarm/AgentOutputSignal.swift:17-70`
- Modify: `Sources/IntakeKit/FlightControl/Swarm/ContestedRelation.swift:16` (`SessionSignals.need: NeedSignal?`)
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/AgentOutputSignalTests.swift`, `Tests/FlightDeckTests/FlightControlL3/Swarm/TaskPromptTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct NeedSignal: Equatable, Sendable { public var kind: NeedKind; public var what: String; public var probe: NeedProbe? }
  // AgentOutputSignal gains: case need(NeedSignal)
  ```
- `BLOCKED: need credential: OpenAI test API key` emits `.blocked(rest)` and
  `.need(NeedSignal(kind: .credential, what: "OpenAI test API key", probe: nil))`.
- An `fd-blocked` block with `"need":{"kind":"infra","what":"…","probe":{…}}` emits `.need`
  with that probe.
- An unknown kind falls back to `.approval`.
- The prompt keeps the existing BLOCKED line and form rules. It adds:
  - the need form and its kinds
  - "Commit the work you have finished before you write a need."
  - "Read `br comments <id>` first: an earlier attempt may have left notes."
  - The existing "never ask for a password, API key or token as a field" line now points to the
    need form.

- [ ] **Step 1: Write failing tests.**
  - `testNeedLineEmitsNeed`.
  - `testNeedJSONEmitsProbe`.
  - `testPlainBlockedHasNoNeed`.
  - `testNeedInUserRecordIgnored`: the task prompt's own text never produces `.need`.
  - `TaskPromptTests.testPromptDescribesNeedForm`.
  - `testPromptStillWithinBudget`: a long task's tail still fits within `TaskPrompt.budget`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=AgentOutputSignalTests ./scripts/test-logic.sh` and
  `FD_TEST_LOCAL=1 FD_TEST_FILTER=TaskPromptTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Update all four `signals` callers if the switch is exhaustive:
  `TranscriptWatcher.swift:281`, `CodexRolloutWatcher.swift:183`, `OpenCodeRuntime.swift:460`
  and `GrokRuntime.swift:428`.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): swarm agents can emit a need`.

### Task 10: The controller frees the slot on a need

**Files:**
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmBackend.swift:8-19,25+` (protocol and `BrSwarmBackend`)
- Modify: `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmTestSupport.swift:16` (`FakeSwarmBackend`)
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift:327-359` (record `.need`, and act on it in `agentActivityChanged(_, busy: false)`)
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift` (add `releaseForNeed`)
- Modify: `Sources/IntakeKit/FlightControl/Swarm/SwarmRecord.swift:232` (`SwarmLogEntry.Kind.need`)
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmAnnotations.swift:40-46` (marker)
- Test: `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmNeedReleaseTests.swift`, `BrSwarmBackendTests.swift`

**Interfaces:**
- Consumes: `NeedSignal`, `NeedBlock.appending`, `Need.labels`.
- Produces:
  ```swift
  // SwarmBackend additions
  func openNeeds(project: String) async -> [(id: String, need: Need)]          // br list --status deferred -l need --json, parse descriptions
  func createNeed(title: String, need: Need, project: String) async -> String?  // br create … --status deferred -l need,need:<kind> --json
  func addDependency(_ dependent: String, on dependency: String, project: String) async -> Bool  // br dep add … --type blocks
  func comment(_ id: String, _ text: String, project: String) async -> Bool      // br comments add
  func dirtyPaths(project: String) async -> [String]                            // git status --porcelain
  // SwarmController
  func releaseForNeed(session: UUID, signal: NeedSignal, summary: String) async
  ```
- **What `releaseForNeed` does, in order:**
  1. It links to an open need whose `probe` equals the signal's probe (when both are non-nil),
     or whose title equals `signal.what`. Otherwise it creates a need with `source: .blocked`
     and `evidence: summary`.
  2. It runs `addDependency(task, need)`.
  3. It runs `comment(task, "Blocked on <need>: <summary>" + dirty-paths list if any)`.
  4. It runs `returnToOpen(task)`.
  5. It releases the lease, then sets `state = .done`, `task = nil`, `lastTask = task` and
     `marker = "blocked on <need>"`.
  6. It logs `.need`, then runs `tick()` and `settle()`.

  If create or dep fails, it logs `.error`, leaves the agent as it is (the blocker card still
  shows) and files nothing partial.
- The marker reads "released: blocked on <need>". `.done` with this marker is never reused,
  because `isLive` is false.

- [ ] **Step 1: Write failing tests** with `SwarmRig`:
  - `testNeedAtTurnEndFreesSlotAndClaimsNext`:
    - Setup: a working agent on `fx-1` with `fx-9` ready. Record `.blocked` and `.need`, then
      call `agentActivityChanged(session, busy: false)`.
    - Asserts: the backend created one need, `deps == [("fx-1", need)]` and
      `returned == ["fx-1"]`. The agent is `.done` with marker `"blocked on <id>"`, and `fx-9`
      is claimed.
  - `testSpokeBeforeTurnEndFilesNothing`: `.need`, then `.spoke`, then idle, so nothing is
    created and the agent is still working (Review Focus 2).
  - `testSecondAgentLinksExistingNeed`: an `openNeeds` match by probe adds a dep only and no
    create (Review Focus 3).
  - `testPlainBlockedKeepsSlot`: `.blocked` without `.need`, then idle, so the agent keeps its
    slot and the blocker card still lists it.
  - `testCreateFailureLeavesAgent`.
  - `BrSwarmBackendTests.testCreateNeedArgv` and `testDirtyPaths`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmNeedReleaseTests,BrSwarmBackendTests,SwarmBlockerTests ./scripts/test-unit.sh`.
  Expected: FAIL. (`SwarmBlockerTests` must stay green after the change.)
- [ ] **Step 3: Implement.** `SwarmService.recordSignals` stores `.need` in `SessionSignals.need`,
  and the existing `.spoke` clear also clears `need`. `agentActivityChanged(busy: false)` with a
  stored need calls `controller(forProject:)?.releaseForNeed`, then clears the stored need.
- [ ] **Step 4: Run the tests again, plus the whole `FlightControlL3/Swarm` folder**
  (`FD_TEST_FILTER=Swarm`). Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): a need frees the swarm slot`.

### Task 11: "N needs waiting" in the swarm header and the intake row

**Files:**
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmAnnotations.swift:59-70` (`header` gains `needsWaiting: Int`)
- Modify: `Sources/FlightDeck/FlightControl/Swarm/SwarmService.swift:91` (`summary(forProject:eta:)` counts unmet need beads that have at least one open dependent, from `openNeeds`, cached and refreshed in `taskSetChanged`)
- Modify: `Sources/FlightDeck/Intake/IntakeRow.swift:21-31` (chip)
- Test: `Tests/FlightDeckTests/FlightControlL3/Swarm/SwarmHeaderTests.swift`

**Interfaces:**
- Consumes: `SwarmBackend.openNeeds`, `NeedQueue.unmetCount`.
- Produces: the header segment `"\(n) needs waiting"` (`"1 need waiting"` when n == 1), after
  `waiting`. The `IntakeRow` chip shows the same text from the intake's `NeedQueue.unmetCount`,
  and is hidden at 0.

- [ ] **Step 1: Write failing tests.** `testHeaderShowsNeedsWaiting` expects
  `"swarm 4/5 · 2 needs waiting"`. `testSingularNeed`. `testZeroHidden`.
- [ ] **Step 2: Run** `FD_TEST_LOCAL=1 FD_TEST_FILTER=SwarmHeaderTests ./scripts/test-unit.sh`.
  Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit** with `feat(needs): needs waiting in the swarm header and intake row`.

### Task 12: End-to-end verification

**Files:**
- Create: `docs/superpowers/research/2026-11-29-human-needs-verification.md` (the evidence)

- [ ] **Step 1: Gate.** In a scratch beads repo, release a two-task plan that shares a need.
  `br ready` lists neither task and not the need. Mark met with a passing env probe, and
  exactly those two tasks become ready.
- [ ] **Step 2: Replay.**
  - Re-plan the fieldapp intake text that produced fdq, srs, 1r1, lg6 and pi4. Use a copy of
    the plan in a new intake; do not touch fieldapp's beads.
  - Confirm that the Needs queue holds every need in the spec's table before release:
    - lg6 has one need with Anthropic and OpenAI alternatives.
    - 1r1 has three separate needs.
    - No two needs ask for the same input.
  - Record the queue.
- [ ] **Step 3: Probe scope.** With a key set on one account of a two-account pool, the probe
  fails and the result names the other account.
- [ ] **Step 4: Block.** Run a one-agent swarm on a scratch task whose prompt makes the agent
  emit `BLOCKED: need credential: X`. Confirm the slot is freed within one fill, the task is
  open behind a new need, and the next ready task is claimed.
- [ ] **Step 5: Question.** Have the agent emit a plain `BLOCKED:` question. The slot is kept, and
  the blocker-card reply reaches the same session.
- [ ] **Step 6: Run the full gate** with `./scripts/test-unit.sh`, then commit the evidence
  doc with `docs: human needs verification`.
