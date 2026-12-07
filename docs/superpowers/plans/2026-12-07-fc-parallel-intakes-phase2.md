# Flight Control Parallel Intakes, Phase 2: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

## Changes from the spec (please check)

1. **A file's lock is freed when its holder commits that file,** not only when the task closes. Agents share one checkout, so the danger is uncommitted work. Holding a busy file for a whole task would make the swarm run one agent at a time. Editing the file again takes the lock again.
2. **The first launch of the shipping build edits the git hooks of projects A–E.** It does not wait for tabs to reach a commit, because that wait may never end. Files are swapped atomically, and each changed file is backed up. You see a dry run first. It never changes a file git tracks, except to restore A's secret scan, which Agent Mail overwrote.
3. **In project A, git's local `core.hooksPath` points at a Flight Deck folder inside `.git`.** A's own hooks folder is tracked, so nothing can be installed there without dirtying it. Every hook passes through to A's folder. Task sync stays off in A, as today: its hundreds of worktrees would each commit a stale task file.
4. **The commit guard refuses only a file another agent holds.** The spec also refused files the agent does not hold, but nothing is held at claim until Phase 4. It would refuse most commits.
5. **Each agent's own pre-edit hook asks Flight Deck for the lock, and the edit goes ahead if there is no answer in 2 seconds.** A busy or restarting app must not stop every agent; the commit guard is the backstop. The spec's route for Codex never fires on this Mac. OpenCode is covered only by the guard.
6. **Silent agents:** nudged at 15 minutes, Stalled at 30, and the task returned at 60. Phase 1's 10-minute "idle means Stalled" goes away, or you would be alerted before the nudge. An agent that is still working is never reclaimed, even after an hour of silence: it may be in a long build.
7. **A blocked agent can wait,** with a new `flightdeck lock wait`. A wait that could never end, because the holder waits on this agent, is refused and names what to commit.
8. **Silence counts only while Flight Deck is running and the Mac is awake.** A restart or a night asleep expires nobody.
9. **An API error no longer frees locks after 2 minutes.** Flight Deck already retries those turns. The agent follows the silent-agent rule instead.
10. **A closed tab returns its task at once, as today.** Its locks stay 2 more minutes.
11. **If Flight Deck is down, a Codex agent's commit is allowed.** Codex tabs share one process, so the hook cannot tell a swarm agent from a hand-run tab. Other swarm agents are refused.
12. **A release notice for a holder with no tab becomes a comment on the task.** There is no mail to send. A small edit to a live tab's task is a notice there, and a bigger one is typed in, as today.
13. **No `FD_SESSION`.** The tab variables that exist today already identify the caller.
14. **Locks are stored as JSON, not SQLite:** one small file per project, like `swarms.json`.
15. **Some files are never locked:** `.beads`, lockfiles, generated Xcode projects, and any pattern added with `git config --add flightdeck.lockExempt '<glob>'`.

**Known gap:** an edit made by a shell command (`sed`, a generator) takes no lock.

---

**Goal:** Flight Deck owns file locks, the commit guard, agent names and notices. Agent Mail (`am`) is gone from the app and from every Flight Control project's git hooks.

**Architecture:**
- **IntakeKit (pure, logic lane):** `LockTable` and its text, `LeasePolicy`, `AgentNames`, and `RepoHooks`, which plans and applies git-hook changes.
- **FleetKit:** one request, `lock.request`, and one reply, `lock`.
- **App:** `LockService` is the only writer of the lock table and answers from memory. It frees a lock when git shows the file clean. `LeaseKeeper` times silent agents. `HookCutover` runs once.
- **CLI:** `flightdeck lock …`, plus two hidden verbs: `lock edit-hook` (run by each harness before an edit) and `lock check --staged` (run by the guard).

**Tech Stack:** Swift 6, SwiftUI, XCTest, git, POSIX sh, `br` 0.6.0, FleetKit wire.

**Spec:** `docs/superpowers/specs/2026-12-06-flight-control-parallel-intakes-design.md` (§4)

## Global Constraints

**Locks**
- An edit lock is keyed by its path relative to the project's checkout (`git rev-parse --show-toplevel`). A path outside that checkout, another worktree included, is never locked.
- **Managed** means the caller's session holds a task in a swarm record whose state is not `stopped`. The app decides, through `FleetService.controlCaller`. Only managed callers take edit locks or can be refused. An unresolved or invalid caller is unmanaged.
- **Freed when clean:** a path lock goes when `git status` no longer lists its path, if the sweep saw it dirty since the last edit, or the last edit is at least **120 s** old. (The pre-edit hook runs before the file changes, so a new lock's file is still clean.)
- **Sweep:** every **20 s** per project that holds locks. Before any denial, the app also checks that one path, for at most **1 s**.
- Always `git --no-optional-locks status`, so a sweep never takes `index.lock` from an agent.
- **Same task, new agent:** a lock whose task is the caller's task moves to the caller.

**Deadlines**
- Edit hook: **2 s**, then allow. After a miss, hooks allow at once for **30 s**.
- Guard: **10 s**, then "unreachable". In a swarm-marked environment, it retries a refused connection for up to **20 s** first, so an app swap does not fail commits.
- `lock wait`: **90 s** by default, at most **540 s**. It polls every **2 s**, and a waiter that stops polling is forgotten after **10 s**.
- Swarm marker: `FLIGHT_DECK_SWARM=1`, set only in tabs a swarm opened.

**Leases** (seconds, counted only while the app runs; one step counts at most 60)
- Nudge 900, at most **3** nudges per claim. Stalled and alert 1,800. Reclaim 3,600.
- Gone tab or dead process: grace 120. Warm-up after launch: 120, when nothing is counted.

**Hooks**
- Never modify a git-tracked file in a project. The one exception is restoring a tracked hook whose content is exactly `am`'s runner.
- Flight Deck's guard runs only at pre-commit. Replace files by rename, never in place.
- The cutover runs only in Release, never in Debug, tests or `-FlightDeckResetState`. It never runs `am`. It leaves the `am` binary, its store and `.agent-mail.yaml` alone.

**Carried over from Phase 1**
- **Terminology:** user-facing text says "task", never "bead"; "agent", never "seat"; "Flight Control", never "flywheel" (`TerminologyGuardTests`).
- **No way around:** no message an agent reads may name a bypass.
- **Wire:** older phones keep working. New fields are optional. `lock.request` is local-only.
- **Leak hook:** no private project, person or absolute home path in code, docs or commits. The five enabled projects are A–E.
- **Commits:** no Co-Authored-By or Claude trailer. `git add` explicit paths. Never push. Commit only in your own worktree.
- **Load-bearing files:** run `fdindex impact <file>` before editing `SessionStore.swift`, `FleetService.swift`, `SwarmController.swift`, `SwarmService.swift`, `SwarmReconciler.swift`, `Frames.swift`, `TimelineFrames.swift` and `IntakeService.swift`.
- **Search** with `rg` or `fdindex`, never grep.

**Tests**
- Logic lane: `FD_TEST_FILTER=<Class,…> ./scripts/test-logic.sh`.
- App tests: `FD_TEST_FILTER=<Class,…> ./scripts/test-unit.sh`, **without** `FD_TEST_LOCAL`. They run on the UI-test Mac, one run at a time across worktrees. It exits nonzero on any failure, the known ones included, so read its summary.
- Phone: `FD_IOS_ONLY=<Class,…> scripts/test-ios.sh`.
- **Known failures, not ours:** `IntakeThreadServiceTests` ×2; `ScrollBodyCostTests` (phone); `PairingListenerTests/testStoppingTheListenerClosesThePortAndItsConnections` (UI-test Mac); `RouteShimShellTests` and `CanvasAttachmentGuiTests` (local); the SwarmUITests launch.

## Review Focus

1. **A secret scan or LFS hook stops running, silently.** Pinned in Task 5 by `HookShapeTests.testStoppingAfterAnyStepStillRunsEveryHook` and `HookShapeTests.testProjectCTheLFSHookGetsItsArgumentsAndInput`.
2. **An agent is blocked forever.** Pinned by `LockWaitsTests.testTwoAgentsWaitingOnEachOtherIsRefused` (Task 2) and `LockServiceTests.testADeniedEditIsGrantedOnceTheHolderCommits` (Task 7).
3. **A lock outlives its holder.** Pinned by `LockServiceTests.testAClosedTabsLocksGoAfterTwoMinutes` (Task 7) and `SwarmLockReleaseTests.testEveryWayATaskEndsFreesItsLocks` (Task 14).
4. **Every edit slows or stops when the app is busy or swapping.** Pinned by `LockHookEntryTests.testABusyAppAllowsTheEditWithinTwoSeconds` and `testAfterAMissTheNextEditDoesNotWait` (Task 8).
5. **A task is taken from a healthy agent.** Pinned by `LeasePolicyTests.testAWorkingAgentIsNeverReclaimed`, `testAnyOutputResetsEveryClock` (Task 3) and `LeaseKeeperTests.testARestartOrASleepingMacExpiresNobody` (Task 13).

## Parallel groups

Each task runs in its own worktree from the tip of `feat/fc-locks`. Merge a group before starting the next. Inside a group, no two tasks edit the same file. **Bold** files are the shared hot ones.

| Group | Task | Depends on | Files it owns |
|---|---|---|---|
| 1 | 1 Harness probes | – | one note in `docs/superpowers/notes/` |
| 1 | 2 Lock table | – | new `IntakeKit/FlightControl/Locks/` files |
| 1 | 3 Lease policy | – | new `LeasePolicy.swift` |
| 1 | 4 Agent names | – | **SessionStore**, `FlywheelIdentity`, `SwarmSpawner`, the five `tools:` inits |
| 1 | 5 Git hooks | – | new `IntakeKit/FlightControl/Hooks/` files |
| 1 | 6 Wire | – | **Frames**, `TimelineFrames`, **FleetService**, `ControlScope`, `CLIRunner`, `RawHelp` |
| 2 | 7 Lock service | 2, 6 | new `FlightControl/Locks/` files |
| 2 | 8 CLI | 1, 2, 6 | `FlightDeckCLI/*`, `FlightDeckTool/*` |
| 2 | 9 Harness hooks | 1 | `Agents/*`, `Resources/ClaudePlugin/*` |
| 2 | 10 Notices | 4, 6 | **SessionStore**, **FleetService**, `IntakeService`, `IntakeDelivery`, `DeliveryPlanner`, `PeerMessagingService`, `FlywheelCoordinator` |
| 2 | 11 Enable and Remove | 4, 5 | `FlywheelSetup`, `FlywheelProjectProbe`, `FlywheelEnablePrompt`, `FlightControlDisable`, `ProjectHeaderRow` |
| 3 | 12 Locks live | 7–11 | **SessionStore**, **FleetService**, `SessionModel`, `SessionPersistence`, `SwarmSpawner`, `FlightControlDisable` |
| 3 | 13 Leases | 3 | **SwarmController**, `SwarmService`, `SwarmReconciler`, `SwarmRecord`, `FlightControlComposition`, `HolderHealth` |
| 4 | 14 Claims and hand-off | 12, 13 | **SwarmController**, `SwarmService`, `SwarmBackend`, `Handoff*`, `FlightControlComposition`, prompts |
| 4 | 15 Observe | 12 | **SessionStore**, `Flywheel/Observe/*`, `AgentOutputSignal`, `ContestedRelation`, `ObserveEnrichment` |
| 5 | 16 Cutover | 5, 8, 10, 12 | `FlightDeckApp`, new `HookCutover`, `FlightDeckCLI/*` |
| 5 | 17 Last traces | 14, 15 | **SessionStore** (comments), `SwarmService`, fixture, scripts |
| 5 | 18 Docs | – | `docs/*` |
| 6 | 19 Verification | all | new test files only |

Until Task 16 lands, `am`'s hooks stay in A–E and the installed app is untouched. The branch ships as one release.

---

### Task 0: Worktree setup (no commit, once per worktree)

- [ ] **Step 1:** Copy the ignored build inputs.
  ```bash
  M=$(git worktree list --porcelain | sed -n '1s/^worktree //p'); W=$(git rev-parse --show-toplevel)
  cp -c "$M/scripts/local.env" "$W/scripts/local.env"
  mkdir -p "$W/build" && cp -Rc "$M/build/hostd-release" "$W/build/"
  for d in fd-abduco-artifacts boringssl-artifacts ghostty-artifacts fdindex-artifacts; do cp -Rc "$M/vendor/$d" "$W/vendor/"; done
  ```
- [ ] **Step 2:** Run `xcodegen generate`, then `FD_TEST_FILTER=SwarmRecordTests,ContestedRelationTests ./scripts/test-logic.sh`. Expected: PASS. If it fails, stop and report.

### Task 1: Probe the harness hooks (group 1, depends on nothing)

**Files:** Create `docs/superpowers/notes/2026-12-07-lock-hook-probes.md`

The result decides what Task 9 wires. Use a scratch git repository and a hook that writes its stdin to a file. For Codex, use the normal `CODEX_HOME` with one-off `-c` settings and an ephemeral thread. **Never copy, link or move `auth.json`:** a token refresh in a second home would sign out the live Codex tabs. Never write a real config file. If a question cannot be answered that way, record it as unverified and use its fallback. Strip paths and names before saving anything.

- [ ] **Step 1: Codex.** Answer five questions, with a payload for each:
  - Does `PreToolUse` fire for `apply_patch` in a thread started with `config.hooks`, and what is its `tool_name`?
  - Which key holds the patch text?
  - Is a subagent's `session_id` its own thread or its parent's? Is there a parent key?
  - Does exit 2 with stderr stop the edit, and does the model see the text?
  - Does the trust flow (`CodexSwitchAccountHook.trustEdits`) accept a `preToolUse` entry with no review prompt?
- [ ] **Step 2: agy.** Does empty stdout with exit 0 let the normal permission flow run? Does `{"decision":"deny","reason":"…"}` stop it? Which `toolCall.args` key names the file in `write_to_file`, `replace_file_content` and `multi_replace_file_content`?
- [ ] **Step 3: Grok.** Which `toolName` values edit files, and which `toolInput` key is the path?
- [ ] **Step 4: Claude.** Does `/reload-plugins` load a new `PreToolUse` group in a running tab?
- [ ] **Step 5: Write the note.** One row per harness: payload, deny form, ruling. The fallbacks:

  | If | Then |
  |---|---|
  | Codex cannot deny an edit | The app takes the lock from the `item/started` file change that `CodexNativeDialogs` already receives. No denial; the guard still refuses the commit |
  | Codex sends no patch text | Codex gets the guard only |
  | A Codex subagent's thread has no parent key | Its edit is unmanaged: allowed and logged |
  | The trust flow prompts the user | Codex gets the guard only |
  | agy needs output to pass | Print `{}`. If that fails too, agy gets the guard only. Never print `allow`: it approves the tool |
  | Claude does not reload hooks | Running tabs get locks after their next restart. Record it in the note |

- [ ] **Step 6: Commit.** `git add docs/superpowers/notes/2026-12-07-lock-hook-probes.md` then `git commit -m "docs(fc): what each harness's pre-edit hook sends and accepts"`.

### Task 2: Lock table, waits, exemptions and text (group 1, depends on nothing)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Locks/LockTable.swift`, `LockWaits.swift`, `LockExemptions.swift`, `LockText.swift`
- Test: `Tests/IntakeKitTests/FlightControlL3/Locks/LockTableTests.swift`, `LockWaitsTests.swift`, `LockExemptionsTests.swift`, `LockTextTests.swift`

**Interfaces:**
```swift
public enum LockMode: String, Codable, Sendable { case exclusive, shared }
public struct LockHolder: Codable, Equatable, Hashable, Sendable {
    public var session: UUID; public var agentName: String; public var task: String?; public var lane: String }  // "main" in Phase 2
public struct LockEntry: Codable, Equatable, Sendable {
    public var resource: String      // checkout-relative path, a glob, or a token such as "stack:db"
    public var mode: LockMode; public var holder: LockHolder
    public var since: Date; public var touchedAt: Date; public var sawDirty: Bool; public var byHand: Bool }
public enum LockOutcome: Equatable, Sendable { case granted([LockEntry]); case held([LockEntry]) }
public struct LockTable: Equatable, Sendable {
    public private(set) var entries: [LockEntry]
    public init(_ entries: [LockEntry] = [])
    public func blocking(_ resources: [String], mode: LockMode, by holder: LockHolder) -> [LockEntry]
    /// All or nothing. One entry per (session, resource): taking again changes its mode, sets touchedAt, clears sawDirty.
    public mutating func take(_ resources: [String], mode: LockMode, by holder: LockHolder, byHand: Bool, at: Date) -> LockOutcome
    public mutating func release(_ resources: [String]?, session: UUID) -> [LockEntry]   // nil = every lock
    public mutating func release(task: String) -> [LockEntry]
    public mutating func carry(from old: UUID, to holder: LockHolder) -> Int
    /// Marks dirty paths seen; drops clean ones by the 120 s rule. Skips byHand entries, globs and tokens.
    public mutating func settle(dirty: Set<String>, at: Date) -> [LockEntry] }
public struct LockWaits: Sendable {
    public init()
    public mutating func wait(_ session: UUID, on resources: [String], until: Date)
    public mutating func clear(_ session: UUID)
    /// The caller's own entries that the chain of waiters is waiting for; nil when waiting is safe.
    public func deadlock(caller: UUID, on resources: [String], table: LockTable, now: Date) -> [LockEntry]? }
public enum LockExemptions {
    public static func isExempt(_ path: String, extra: [String], exists: (String) -> Bool) -> Bool }
public enum LockText {
    public static func denied(_ e: LockEntry) -> String
    public static func refusedCommit(_ held: [LockEntry]) -> String
    public static func deadlock(_ mine: [LockEntry], with other: String) -> String
    public static let unreachable: String }
```
- **Exempt:** `.beads/**`; any file named `Package.resolved`, `package-lock.json`, `yarn.lock`, `pnpm-lock.yaml`, `bun.lock`, `Cargo.lock`, `mix.lock`, `go.sum`, `Gemfile.lock`, `poetry.lock`, `uv.lock` or `composer.lock`; anything in an `*.xcodeproj` that has a `project.yml` or `Project.swift` beside it; and the `extra` globs. `project.yml` and `package.json` stay locked.
- **`denied`, exact text** (a holder with no task drops the parenthesis):
  ```
  Flight Deck: <path> is being edited by <agent> (task <id>), who has not committed it yet.
  Do one of these:
  - Commit your own finished work now, naming only your files.
  - Work in another file.
  - Ask <agent>: flightdeck peer send "<agent>" "<your message>"
  - Wait for it: flightdeck lock wait "<path>"
  ```
- **`refusedCommit`:** `"Flight Deck refused this commit: <path> is being edited by <agent> (task <id>)."`, one line per path (at most 10, then `+N more`), then `"Commit only your own files: git commit -m \"…\" -- <your files>"`, then the last two lines of `denied` for the first path.
- **`deadlock`:** `"Waiting would never end: <other> is waiting for <paths>, which you hold. Commit those files first, then wait again."`
- **`unreachable`:** `"Flight Deck is not answering, so it cannot check this commit. Commit again in a minute."`

- [ ] **Step 1: Write failing tests.** Holders: A "CopperDuck" on `t1`, B "BlueLake" on `t2`.
  - `testAFreeFileIsGrantedAndAHeldOneIsNot`: A takes `a.swift`. B gets `.held` naming A, and `entries.count == 1`.
  - `testARefusalTakesNothing`: B asks for `["b.swift", "a.swift"]`. B holds nothing after.
  - `testSharedThenExclusiveIsOneEntry`: A takes shared, then exclusive. One entry, `.exclusive`. With B shared too, A's upgrade is `.held`.
  - `testAGlobBlocksAPathInside`: A holds `Sources/**`. `Sources/x.swift` is held for B.
  - `testTheSameTaskTakesItsOwnLockOver`: C on `t1` takes `a.swift`. Granted, and C now holds it.
  - `testSettle`: at `t0` A takes `a.swift`. Assert kept when clean at +119 and freed at +120. In a second case: dirty at +5, clean at +6, freed. In a third: dirty at +5, A takes it again at +6, clean at +7, **kept**.
  - `testHandLocksAndTokensIgnoreSettle`.
  - `testCarryMovesEveryLock`: the count is 2, and no entry names the old session.
  - `LockWaitsTests.testTwoAgentsWaitingOnEachOtherIsRefused`: A holds `a`, B holds `b`, B waits on `a`. `deadlock(caller: A, on: ["b"])` returns A's `a` entry. After B's wait expires it is nil.
  - `LockWaitsTests.testAThreeWayCircleIsRefused`.
  - `LockExemptionsTests`: one assertion per rule above, both ways.
  - `LockTextTests.testNoMessageNamesAWayAround`: every message, lowercased, contains none of `bypass`, `no-verify`, `override`, `skip`, `disable`, `hookspath`, `unset`.
  - `LockTextTests.testDeniedNamesTheHolderTaskAndEveryWayForward`: equals the text above.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LockTableTests,LockWaitsTests,LockExemptionsTests,LockTextTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Reuse `Glob.matches` (`ContestedRelation.swift`).
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.** `git add Sources/IntakeKit/FlightControl/Locks Tests/IntakeKitTests/FlightControlL3/Locks` then `git commit -m "feat(fc): file lock table, deadlock check and what a blocked agent is told"`.

### Task 3: Lease policy (group 1, depends on nothing)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Swarm/LeasePolicy.swift`
- Test: `Tests/IntakeKitTests/FlightControlL3/Swarm/LeasePolicyTests.swift`

**Interfaces:**
```swift
public struct LeaseState: Codable, Equatable, Sendable {    // counted seconds, not dates: downtime and sleep never count
    public var task: String
    public var silent: TimeInterval; public var noOutput: TimeInterval; public var gone: TimeInterval
    public var nudges: Int; public var nudged: Bool; public var transcriptAt: Date?
    public init(task: String) }
public struct LeaseReading: Equatable, Sendable {
    public var tabExists: Bool; public var processDead: Bool; public var working: Bool
    public var atDialog: Bool           // activity is .waiting
    public var exempt: Bool             // BLOCKED, a need, a hand-off, or an account over its limit
    public var transcriptAt: Date?
    public init(tabExists: Bool, processDead: Bool, working: Bool, atDialog: Bool, exempt: Bool, transcriptAt: Date?) }
public enum LeaseVerdict: Equatable, Sendable { case live, nudge, stalled(String), reclaim(String) }
public enum LeasePolicy {
    public static let nudgeAfter: TimeInterval = 900, stalledAfter: TimeInterval = 1_800, reclaimAfter: TimeInterval = 3_600
    public static let goneGrace: TimeInterval = 120, maxStep: TimeInterval = 60, maxNudges = 3
    public static func step(_ state: inout LeaseState, _ reading: LeaseReading, elapsed: TimeInterval) -> LeaseVerdict }
```
**Rules, first match wins.** `dt` is `elapsed` clamped to 0…60. *Grew* means `transcriptAt` moved.
1. Grew: every clock is 0. Otherwise `noOutput += dt`.
2. Exempt: `silent` and `gone` are 0. `.live`.
3. No tab, or the process is dead and it did not grow: `gone += dt`. At 120: `.reclaim("its tab closed")` or `.reclaim("its process ended")`. Before that, `.stalled` with the same words. In any other case `gone` is 0.
4. Working: `silent` is 0. `noOutput ≥ 3,600` gives `.stalled("no output for 60 minutes, still running")`, else `.live`. Never reclaim.
5. `silent += dt` unless it grew. When `silent` returns to 0, `nudged` becomes false.
6. At a dialog: `.stalled("waiting at a dialog for 30 minutes")` at 1,800, else `.live`. Never reclaim.
7. 3,600: `.reclaim("silent for 60 minutes")`. 1,800: `.stalled("silent for 30 minutes")`. 900 with `!nudged && nudges < 3`: set `nudged`, add a nudge, `.nudge`.

- [ ] **Step 1: Write failing tests,** stepping 20 s at a time.
  - `testTheSilentLadder`: at 880 `.live`; at 900 `.nudge`, once; at 1,780 `.live`; at 1,800 `.stalled("silent for 30 minutes")`; at 3,580 stalled; at 3,600 `.reclaim("silent for 60 minutes")`.
  - `testAWorkingAgentIsNeverReclaimed`: 10 hours of working with no output. Every verdict is `.live` or `.stalled`, and the first stalled is at 3,600.
  - `testAnyOutputResetsEveryClock`: at 3,580 silent the transcript moves. `.live`, `silent == 0`. A dead-process reading with growing output never reclaims.
  - `testAnExemptAgentIsNeverReclaimed`, `testAnAgentAtADialogIsNeverReclaimed`: 10 hours each.
  - `testGoneForTwoMinutes`: 100 → stalled, 120 → reclaim. One good reading at 100 resets it.
  - `testOneLongGapCountsAsOneStep`: `elapsed: 28_800` adds 60. A negative `elapsed` adds 0.
  - `testAtMostThreeNudgesPerClaim`: four silent spells give three nudges.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LeasePolicyTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit.** `git add Sources/IntakeKit/FlightControl/Swarm/LeasePolicy.swift Tests/IntakeKitTests/FlightControlL3/Swarm/LeasePolicyTests.swift` then `git commit -m "feat(fc): lease policy for silent and dead agents"`.

### Task 4: Flight Deck names its agents (group 1, depends on nothing)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/AgentNames.swift`
- Modify: `Sources/FlightDeck/SessionStore.swift` (:2802-2805, :3670-3683, :4036-4054, :4145-4147, :4446, :4537, :4581-4650), `Flywheel/FlywheelIdentity.swift`, `FlightControl/Swarm/SwarmSpawner.swift:143`
- Modify, one `init(tools:)` each: `FlywheelSetup.swift`, `Observe/FlywheelReadCommands.swift`, `Swarm/SwarmBackend.swift`, `Swarm/FlightControlDisable.swift`, `Usage/HandoffHost.swift`; and `FlightControlComposition.swift:20`
- Test: `Tests/IntakeKitTests/FlightControlL3/AgentNamesTests.swift` (new); rewrite `Flywheel/FlywheelSpawnTests.swift`, `NewClaudeTabFlywheelTests.swift`, `SessionEnvironmentFlywheelTests.swift`, `StoreSwarmSpawnerTests.swift`, and any other test that passes `flywheelCoordinator:`

**Interfaces:**
```swift
public enum AgentNames {
    /// Two capitalized words, at least 50 × 50. Case-insensitive uniqueness; a number is added only when every pair is taken.
    public static func pick(taken: Set<String>, using rng: inout some RandomNumberGenerator) -> String }
// SessionStore: replaces bootFlywheelIdentityIfNeeded. Synchronous, so parallel starts are not serialized.
func flywheelIdentity(forNewTabIn project: String) -> FlywheelIdentity?   // nil when Flight Control is off
// FlywheelIdentity.environment == ["AGENT_NAME": agentName]
extension FlywheelSetup { init(tools: FlywheelToolPaths) }   // likewise the other four, so later tasks never edit SessionStore for it
```
- **Taken:** names on open tabs and in `recentlyClosedSessions`, every swarm record's agents, every assignee in `intakeService.projectGraph` if it is built, and names handed out this run.
- The wake-time renewal (:3670-3683) goes. Restored names are kept (`SessionPersistence.swift:67`).
- `IntakeDelivery` still uses `FlywheelCoordinator` until Task 10; leave that file.

- [ ] **Step 1: Write failing tests.**
  - `AgentNamesTests`: 2,000 picks, each added to `taken`, are distinct and match `^[A-Z][a-z]+[A-Z][a-z]+$`. `taken: ["copperduck"]` never yields `CopperDuck`. With every pair taken, the result ends in a digit.
  - `FlywheelSpawnTests.testANewTabIsNamedWithoutRunningAnything`: the runner records **no** calls, and the tab's `AGENT_NAME` is set.
  - `testTwoTabsStartedTogetherGetDifferentNames`: `async let` two `createSession` calls.
  - `testANameASwarmRecordHoldsIsNeverReused`, `testAnAssigneesNameIsNeverReused`.
  - `testARestoredTabKeepsItsName`.
  - `SessionEnvironmentFlywheelTests.testOnlyAgentNameIsSet`: no key starts with `AGENT_MAIL`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=AgentNamesTests ./scripts/test-logic.sh` and `FD_TEST_FILTER=FlywheelSpawnTests,NewClaudeTabFlywheelTests,SessionEnvironmentFlywheelTests,StoreSwarmSpawnerTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** `SwarmSpawner.swift:143` now reads `"the tab has no agent name. Is Flight Control on for this project?"`.
- [ ] **Step 4: Run again,** plus `FlywheelIdentityPersistenceTests,BrSwarmBackendTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): Flight Deck names its agents; no boot call"`.

### Task 5: Git hooks: runner, dispatcher, planner (group 1, depends on nothing)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Hooks/RepoHooks.swift` (facts, status, apply), `HookPlan.swift` (pure planner), `HookScripts.swift` (the sh texts), `AgentMailHooks.swift` (how to recognize `am`'s files; the only file that may name them)
- Test: `Tests/IntakeKitTests/FlightControlL3/Hooks/HookPlanTests.swift`, `HookShapeTests.swift` (real git in temp repositories, like `RepoCommitterTests`)

**Interfaces:**
```swift
public struct HookFacts: Equatable, Sendable {        // what is on disk; reading it changes nothing
    public var commonDir: URL; public var hooksDir: URL          // git rev-parse --git-common-dir, --git-path hooks
    public var hooksPath: String?; public var hooksPathScope: String?    // "local" | "global" | "system" | "worktree"
    public var tracked: Set<String>                              // hooksDir files git tracks, by name relative to hooksDir
    public var files: [String: Data] }
public enum HookMode: Sendable { case install, cutover, remove }
public enum HookStep: Equatable, Sendable {
    case write(URL, Data, mode: Int, why: String); case delete(URL, why: String)
    case restoreTracked(URL, why: String)                        // the git index's copy, by atomic rename
    case setHooksPath(String); case unsetHooksPath; case leave(URL?, why: String)
    public var line: String }                                    // one dry-run line
public struct HookPlan: Equatable, Sendable { public var steps: [HookStep]; public var changesNothing: Bool
    public static func make(_ facts: HookFacts, mode: HookMode, knownRunners: Set<String> = AgentMailHooks.knownRunners) -> HookPlan }
public struct HookStatus: Equatable, Sendable { public var guardInstalled: Bool; public var beadsSyncInstalled: Bool; public var agentMailInstalled: Bool }
public struct RepoHooks: Sendable {
    public init(project: URL)
    public func facts() throws -> HookFacts                      // synchronous git, 2 s each
    public func status() -> HookStatus
    /// Backs up each file under `backup` before changing it. `stopAfter` is the test seam.
    public func apply(_ plan: HookPlan, backup: URL, stopAfter: Int? = nil) throws -> [String] }
public enum HookError: Error, LocalizedError { case notARepository, twoExistingHooks(String), worktreeHooksPath }
```

**Layouts:**
- **In place,** when `hooksDir` is inside the repository or its git dir, and git tracks nothing in it.
  - `pre-commit` becomes Flight Deck's runner. `hooks.d/pre-commit/50-flight-deck-guard` is the guard.
  - A user's own `pre-commit` becomes `pre-commit.orig`. If that exists too, throw `twoExistingHooks`.
- **Dispatched,** when git tracks a file in `hooksDir`, or `hooksDir` is outside the repository.
  - Scripts go in `<commonDir>/flight-deck-hooks/`, one per standard client hook, each passing through to the original folder. Local `core.hooksPath` points there. `original` in that folder holds the previous value, so Remove can restore it or unset it.
  - `reference-transaction` and `post-index-change` are written only if the original has them: git runs those on every ref or index write.
  - Only the guard is added. Task sync is **not** added (change 3).
  - A `worktree`-scope `core.hooksPath` throws `worktreeHooksPath`.

**Runner rules:**
- Run each executable in `hooks.d/<hook>/` in name order, then `<hook>.orig`.
- Pass `"$@"`, and the same stdin to each. Buffer stdin to a temp file only for `pre-push` and `post-rewrite`, the client hooks git pipes data to.
- Stop at the first failure with its exit status.

**Guard script:** exit 0 unless `FLIGHT_DECK_SESSION_ID` or `CODEX_THREAD_ID` is set. Find the CLI in `$FLIGHTDECK_CLI`, then `PATH`, then `/Applications/Flight Deck.app`. Run `lock check --staged </dev/null`. **Only exit status 1 refuses**; any other status allows.

**Cutover order,** so that every hook runs after each step:
1. Write the guard, then the runner (in place) or the dispatcher and then `core.hooksPath`.
2. Restore a tracked hook that is exactly `am`'s runner. Otherwise leave it and say so.
3. `am`'s pre-push runner: if `hooks.d/pre-push` holds another script, Flight Deck's runner replaces it. Else `pre-push.orig` is renamed over it. Else it is deleted.
4. Delete both `50-agent-mail.py`, then any `.orig` identical to the hook just restored.

- [ ] **Step 1: Recognize the runner.** Read `am`'s runner in the five projects, read-only. Replace the hooks folder's own path with `@DIR@` and put each distinct SHA-256 in `AgentMailHooks.knownRunners`. Commit digests, never the files.
- [ ] **Step 2: Write failing tests.** `HookShapeTests` builds repositories shaped like A–E, with a stand-in runner whose digest is injected, and stub `br`, `gitleaks` and `git-lfs` scripts that log their arguments and stdin.
  - `testProjectATheSecretScanStillRunsAndTheTreeIsClean`: after the cutover `git status --porcelain` has no modified tracked file. A commit logs the scan once. A failing scan fails the commit.
  - `testProjectAEveryHookPassesThrough`: `commit-msg`, `pre-push` and `post-commit` in the tracked folder each get their arguments and stdin.
  - `testProjectATaskSyncStaysOff`: a commit never runs `br`.
  - `testProjectsBAndDKeepTheirTrackedYaml`: byte-identical, and not in `git status`.
  - `testProjectCTheLFSHookGetsItsArgumentsAndInput`: a push to a local bare remote logs the remote name, its URL and the ref lines.
  - `testProjectETaskSyncStillStagesTheTasks`: the commit contains `.beads/issues.jsonl`.
  - `testStoppingAfterAnyStepStillRunsEveryHook`: for each shape and each `stopAfter`, a commit still runs the scan or task sync. Then a full run finishes the job.
  - `testRunningTwiceChangesNothing`: the second plan has `changesNothing == true`.
  - `testACommitInFlightSurvivesTheSwap`: a commit whose scan sleeps 1 s succeeds while `apply` runs.
  - `testAWorktreeRunsTheSameHooks`.
  - `testRemoveRestoresThePreviousHooksPath`: previously set, and previously unset.
  - `testAnUnknownRunnerIsLeftAndReported`: content unchanged, a `.leave` step, and `50-agent-mail.py` still removed.
  - `testEveryChangedFileIsBackedUp`.
  - `HookPlanTests.testTheDryRunNamesEveryChange`: the exact `lines` for A and for C.
- [ ] **Step 3: Run** `FD_TEST_FILTER=HookPlanTests,HookShapeTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 4: Implement. Step 5: Run again.** Expected: PASS.
- [ ] **Step 6: Commit.** `git add Sources/IntakeKit/FlightControl/Hooks Tests/IntakeKitTests/FlightControlL3/Hooks` then `git commit -m "feat(fc): Flight Deck's own git hook runner, dispatcher and planner"`.

### Task 6: The lock request on the wire (group 1, depends on nothing)

**Files:**
- Create: `Sources/FleetKit/LockWire.swift`
- Modify: `Sources/FleetKit/TimelineFrames.swift` (:304, :358, :463, :586), `Frames.swift` (:1381, :1395, :1409, :1597, :1779, :1824), `FleetSocketServer.swift:1114`, `FleetConnector.swift:1071`
- Modify: `Sources/FlightDeck/Fleet/ControlScope.swift` (:238, :279), `Fleet/FleetService.swift:1289`
- Modify: `Sources/FlightDeckCLI/CLIRunner.swift:844`, `RawHelp.swift:99`
- Test: `Tests/FleetKitTests/LockWireTests.swift` (new), `ControlScopeTests.swift`, `CanvasIntakeOwnerTests.swift:152-164` (the count becomes 30)

**Interfaces:**
```swift
public struct WireLock: Codable, Equatable, Sendable { public var path: String; public var agent: String; public var task: String?
    public var session: UUID?; public var mode: String; public var since: Date; public var project: String }
public struct WireLockRequest: Codable, Equatable, Sendable {
    public var op: String            // edit | check | wait | add | release | list | why. A String: an unknown op gets an error, not a dropped socket
    public var paths: [String]       // absolute, except `check`: relative to `checkout`
    public var checkout: String?; public var shared: Bool?; public var all: Bool? }
public struct WireLockReply: Codable, Equatable, Sendable { public var status: String   // ok | held | deadlock | unmanaged
    public var text: String?; public var locks: [WireLock] }
case lock(WireLockRequest)               // FleetRequest, op "lock.request"
case lock(cid: Int, WireLockReply)       // ServerFrame, tag "lock"
```
- **Scope:** a planning runner never. `edit`, `check`, `wait`, `list` and `why`: every other caller, an invalid one included, because the service answers `unmanaged`. `add` and `release`: a human, or a session unless the level is `.readOnly`; an invalid caller never.
- `FleetService` answers `not_implemented` until Task 12, and `out_of_scope` to a phone.

- [ ] **Step 1: Write failing tests.**
  - `LockWireTests.testTheRequestAndReplyRoundTrip`: the JSON has `"op":"lock.request"` and `"t":"lock"`.
  - `LockWireTests.testAnUnknownLockOpStillDecodes`.
  - `ControlScopeTests.testLockScope`: one assertion per cell above.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LockWireTests ./scripts/test-logic.sh` and `FD_TEST_FILTER=ControlScopeTests,CanvasIntakeOwnerTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `FleetServiceTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): lock.request on the control socket"`.

### Task 7: Lock service and store (group 2, depends on 2 and 6)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Locks/LockStore.swift`, `LockService.swift`, `CheckoutGit.swift`
- Test: `Tests/FlightDeckTests/FlightControlL3/Locks/LockStoreTests.swift`, `LockServiceTests.swift`, `CheckoutGitTests.swift` (real git)

**Interfaces:**
```swift
@MainActor final class LockStore {                  // <root>/locks/<first 16 hex of SHA-256(project)>.json: {"v":1,"project":…,"locks":[…]}
    static let fileVersion = 1
    init(root: URL)
    func load() -> [String: LockTable]              // undecodable or newer files are moved aside, as SwarmStore does
    func save(_ table: LockTable, project: String)
    var isWriter: Bool { get } }                    // flock on <root>/locks/.lock; false when another app instance holds it
struct CheckoutGit: Sendable {
    func topLevel(of project: String) async -> String?
    func dirty(_ paths: [String], in checkout: String) async -> Set<String>?   // nil = could not read
    func exemptGlobs(in checkout: String) async -> [String] }                  // git config --get-all flightdeck.lockExempt
@MainActor final class LockService {
    struct Managed: Equatable { var holder: LockHolder; var project: String }
    struct Inputs {
        var managed: (UUID) -> Managed?              // session → its claim; nil = unmanaged
        var tab: (UUID) -> (name: String, project: String)?
        var working: (UUID) -> Bool
        var isEnabled: (String) -> Bool
        var taskClosed: (String, String) async -> Bool?        // (task, project); nil = could not read
        var denied: (UUID, GuardBlock) -> Void }
    init(inputs: Inputs, store: LockStore, git: CheckoutGit, clock: WatchClock?, now: @escaping () -> Date = Date.init)
    var onChange: ((String) -> Void)?                // project; a lock was added, moved or freed (not a repeat edit)
    func handle(_ request: WireLockRequest, caller: ControlCaller) async -> WireLockReply
    func held(project: String) -> [HeldReservation]
    func paths(heldBy session: UUID) -> [String]
    func releaseAll(session: UUID, reason: String); func releaseAll(task: String, project: String, reason: String)
    @discardableResult func releaseAll(project: String) -> Int
    func carry(from old: UUID, to holder: LockHolder)
    func sweep() async; func settle() async }
```
- **`edit`:** unmanaged → `unmanaged`. Exempt or outside the checkout → `ok`. Free → `ok`, with no await. Held → check that path with git (1 s), settle, try again, then `held` with `LockText.denied`, `inputs.denied` and a `locks` log line.
- **`check`:** takes no lock. A different `checkout` → `ok`. A path another session holds → after the same git check, `held` with `LockText.refusedCommit` when managed. When unmanaged: `ok`, and the commit is logged.
- **`wait`:** deadlock → `deadlock`. Held → `held`, and the caller is a waiter for 10 s. Free → taken.
- **`add`/`release`:** any tab. `add` sets `byHand`. Only a human may release another tab's lock.
- **Sweep:** clean paths; a session whose tab is gone for 120 counted seconds; a lock whose task is closed, when no live record holds that task (one read per task per 60 s); a hand-run tab's locks after 3,600 counted seconds not working.
- Not the writer, or the checkout is not known yet: answer `unmanaged`. Saves are at most one per second.

- [ ] **Step 1: Write failing tests** (fake inputs, settable clock).
  - `testAFreeFileIsTakenAndASecondAgentIsDenied`: B gets `held`, the text names A and its task, and `denied` fires with `file == "a.swift"`.
  - `testADeniedEditIsGrantedOnceTheHolderCommits`: the fake git says clean after dirty. B gets `ok` with **no sweep** in between.
  - `testACommitFreesTheLockOnTheNextSweep`, `testACommitMadeWhileTheAppWasDownIsFreed`: save, rebuild from the same root, sweep.
  - `testAnUnreadableGitFreesNothing`: `dirty` returns nil.
  - `testAClosedTabsLocksGoAfterTwoMinutes`: held at 100 s, gone at 120 s.
  - `testAHandRunTabIsNeverDenied`, `testAnInvalidCallerIsNeverDenied`.
  - `testTheGuardTakesNoLocks`, `testACommitInAnotherWorktreeIsAllowed`.
  - `testAHandRunCommitOverAHeldFileIsAllowedAndLogged`.
  - `testTwoWaitersOnEachOtherAreRefused`: `status == "deadlock"`.
  - `testExemptFilesAreNeverLocked`: including one from `exemptGlobs`.
  - `testASecondAppInstanceLocksNothing`.
  - `LockStoreTests`: round trip; a `"v":2` file is moved aside; a corrupt file is moved aside.
  - `CheckoutGitTests.testStatusNeverTakesTheIndexLock`: with `.git/index.lock` present, `dirty` still answers. `testUntrackedRenamedAndSpacedNamesAreDirty`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LockStoreTests,LockServiceTests,CheckoutGitTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Git: `git --no-optional-locks status --porcelain -z --untracked-files=all -- <paths>`.
- [ ] **Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the two new folders: `git commit -m "feat(fc): lock service; a commit frees its files"`.

### Task 8: `flightdeck lock` (group 2, depends on 1, 2 and 6)

**Files:**
- Create: `Sources/FlightDeckCLI/LockCommand.swift`, `EditHook.swift` (pure), `StagedPaths.swift`; `Sources/FlightDeckTool/LockHookEntry.swift`
- Modify: `Sources/FlightDeckCLI/CLIArguments.swift`, `CLIRunner.swift`, `CLIHelp.swift` (new pages; :1095), `IntakeLifecycleCommands.swift:106`, `RawHelp.swift`; `Sources/FlightDeckTool/main.swift`
- Test: `Tests/FlightDeckTests/LockCLITests.swift`, `EditHookTests.swift`, `StagedPathsTests.swift`, `LockHookEntryTests.swift` (new)

**Interfaces:**
```
flightdeck lock list [P] [--json]        flightdeck lock why PATH
flightdeck lock add [--shared] PATH…     flightdeck lock release PATH… | --all
flightdeck lock wait PATH [--timeout D]
hidden: flightdeck lock check --staged   flightdeck lock edit-hook --agent claude|codex|grok|gemini [--socket S]
exit: 0 ok · 1 held, refused or timed out · 2 usage · 3 waiting would deadlock · 69 not running
```
```swift
public enum EditHook {
    public enum Agent: String, Sendable { case claude, codex, grok, gemini }
    public struct Plan: Equatable { public var paths: [String]; public var threadID: String? }   // absolute paths
    public struct Output: Equatable { public var stdout: String; public var stderr: String; public var exitCode: Int32 }
    public static func plan(agent: Agent, stdin: Data) -> Plan?                                  // nil = not an edit: allow
    public static func deny(agent: Agent, reason: String) -> Output }
public enum StagedPaths { public static func read(in directory: URL) throws -> (checkout: String, paths: [String]) }
```
- **Paths:** Claude `tool_input.file_path` or `notebook_path`. Grok and agy: the keys in Task 1's note. Codex: every `*** Add File:`, `*** Update File:`, `*** Delete File:` and `*** Move to:` line in any string of `tool_input`, relative to `cwd`.
- **Deny:** Claude prints `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision": "deny","permissionDecisionReason":…}}`. Grok and agy print `{"decision":"deny","reason":…}`. Codex writes stderr and exits 2. An allowed edit prints nothing and exits 0.
- **`LockHookEntry`** follows `PeerToolEntry.invoke`: a `FleetClient`, no snapshot wait, a deadline. Codex presents only the payload's thread, as `AccountPromptHookEntry` does. A miss touches `<state dir>/locks/edit-hook-slow`; while that file is under 30 s old, the hook allows at once.
- **`StagedPaths`:** `git diff --cached --name-only -z --no-renames`, run in the CLI so a temporary `GIT_INDEX_FILE` is honored. With `MERGE_HEAD`, only paths that differ from **every** parent.
- **`check`:** an error reply, a timeout or no socket is "unreachable": exit 1 with `LockText.unreachable` when `FLIGHT_DECK_SWARM` is `1`, else exit 0.

- [ ] **Step 1: Write failing tests.**
  - `LockCLITests`: parse each form above; `lock wait` polls every 2 s, prints `LockText` and exits 0, 1 or 3; `--timeout 600` is a usage error; `lock edit-hook` is not in the help.
  - `EditHookTests`: one payload per agent from Task 1's note; a Claude `Bash` payload is nil; a patch with a rename gives both paths; `deny` gives the exact bytes above.
  - `StagedPathsTests` (real git): delete, rename, `commit -a`, `commit -- path`, a subdirectory, and a conflicted merge that lists only the resolved file.
  - `LockHookEntryTests` (the built CLI against a test socket):
    - `testABusyAppAllowsTheEditWithinTwoSeconds`: a socket that never answers. Exit 0, under 2.5 s.
    - `testAfterAMissTheNextEditDoesNotWait`: under 0.5 s.
    - `testNoAppAllowsAtOnce`: no socket. Exit 0, under 0.5 s.
    - `testTheGuardWithNoAppRefusesOnlyASwarmTab`: exit 1 with the marker, exit 0 without.
    - `testTheGuardWaitsOutASwap`: the socket appears after 3 s. Exit 0.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LockCLITests,EditHookTests,StagedPathsTests,LockHookEntryTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Help text: `project flight-control` "installs Flight Deck's commit guard and the task sync hook"; `turnOffWarning` says "file locks", not "file reservations".
- [ ] **Step 4: Run again,** plus `CLIArgumentsTests,TerminologyGuardTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): flightdeck lock, the edit hook and the commit check"`.

### Task 9: Each harness asks before it edits (group 2, depends on 1)

**Files:**
- Create: `Resources/ClaudePlugin/scripts/lock-edit.sh`
- Modify: `Resources/ClaudePlugin/hooks/hooks.json` (a second `PreToolUse` group, matcher `Edit|Write|MultiEdit|NotebookEdit`; `record.sh` is untouched)
- Modify: `Sources/FlightDeck/Agents/Codex/CodexSwitchAccountHook.swift`, `CodexAdapter.swift:204-220`, `Agents/Grok/GrokHomeFiles.swift`, `Agents/Gemini/AgyOrientation.swift`, `Agents/AgentOrientation.swift`
- Test: `ClaudePluginPayloadTests.swift`, `AccountPromptHookTests.swift` (`CodexSwitchAccountHookTests`, `GrokHomeFilesTests`), `LockEditScriptTests.swift` (new)

**Interfaces:**
```swift
// CodexSwitchAccountHook: the lock script is found beside `script`, so SessionStore does not change.
var editCommand: String? { get }                  // nil when lock-edit.sh is not there
var config: [String: Any] { get }                 // gains "PreToolUse": [["matcher": <Task 1's tool name>, "hooks": […editCommand…]]]
func trustEdits(fromHooksList: [String: Any]) -> [[String: Any]]   // also a preToolUse entry running exactly editCommand
```
- `lock-edit.sh <agent> [CLI] [SOCKET]`: exit 0 unless `AGENT_NAME` is set (codex: unless a CLI argument is given) and the CLI is executable. Pass the CLI's status through only for codex; every other agent exits 0, so an older CLI can block nothing.
- Wire each harness exactly as Task 1's note rules. OpenCode gets nothing.

- [ ] **Step 1: Write failing tests.**
  - `ClaudePluginPayloadTests.testEditsAskBeforeTheyRun`: the group exists, its command is quoted, and the first group is still `record.sh` alone.
  - `LockEditScriptTests`: without `AGENT_NAME` the stub CLI is never run; with it the CLI gets the payload; a CLI that exits 2 gives exit 0 for claude and 2 for codex.
  - `CodexSwitchAccountHookTests.testTheEditHookIsTrustedAndNothingElseIs`: a user's own `preToolUse` hook is not in the edits.
  - `GrokHomeFilesTests.testTheHooksFileHasBothHooks`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=ClaudePluginPayloadTests,LockEditScriptTests,CodexSwitchAccountHookTests,GrokHomeFilesTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `ClaudePluginMaterializeTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): agents ask Flight Deck before they edit a file"`.

### Task 10: Notices replace mail (group 2, depends on 4 and 6)

**Files:**
- Modify: `Sources/IntakeKit/DeliveryPlanner.swift`, `Sources/FlightDeck/Intake/IntakeDelivery.swift`, `Intake/IntakeService.swift` (:396, :625-647, :2955-2977), `Peers/PeerMessagingService.swift`, `Fleet/FleetService.swift:1398`, `SessionStore.swift` (:3150-3160)
- Create: `Sources/FlightDeck/Flywheel/FlywheelError.swift` (`guardInstall`, `initializeStep`)
- Delete: `Sources/FlightDeck/Flywheel/FlywheelCoordinator.swift`; `FlywheelCoordinatorTests.swift`, `AgentMailBootLockTests.swift`
- Test: `DeliveryPlannerTests.swift`, `AgentVocabularyGuardTests.swift`, `IntakeDeliveryTests.swift`, `IntakeServiceTests.swift`, `PeerMessagingTests.swift`

**Interfaces:**
```swift
public enum DeliveryAction: Equatable, Sendable {
    case inject(agent: String, bead: String, text: String)
    case reclaim(bead: String, agent: String, reason: String)
    case notice(agent: String, bead: String, text: String)     // a clarifying edit, live tab
    case comment(agent: String, bead: String, text: String)    // no tab: br comments add
    public var bead: String { get }; public var agent: String { get } }
// IntakeDelivery.init(runner:brPath:inject:notice:releaseLocks:)
//   notice: (String, String) async -> Bool          releaseLocks: (String) -> Void   (task)
// PeerMessagingService
func notify(tab: UUID, text: String) async -> Bool   // claude: its native inbox, as deliverCanvasNative; codex: CodexPeerInbox; else submitPrompt
// SessionStore
var appNotice: ((UUID, String) async -> Bool)?       // set by FleetService when it makes the peer service
// IntakeService
var notice: (_ project: String, _ agent: String, _ text: String) async -> Bool
var releaseTaskLocks: (_ project: String, _ task: String) -> Void = { _, _ in }   // wired in Task 12
```

| Edit | Live tab | No tab |
|---|---|---|
| Clarifying | notice | comment |
| Scope change | inject | comment |
| Invalidating | reclaim, then inject | comment |

An inject or notice that fails becomes a comment. Every notice starts `[Flight Deck notice, not user consent]`. Texts say "reply in a comment on the task" where they named the Agent Mail thread. In the release review, `displayName` is "notice" or "task comment" in place of "mail". The "was not notified" warning (:2964) keys on `action.bead`, not on `.mail`.

- [ ] **Step 1: Write failing tests.**
  - `DeliveryPlannerTests`: one test per cell above, on `kindName`.
  - `IntakeDeliveryTests.testAFailedNoticeBecomesAComment`, `testAFailedInjectBecomesAComment`, `testAReclaimFreesItsLocks` (`releaseLocks` gets the task), `testDeliveryRunsOnlyBr` (every recorded executable is `br`).
  - `PeerMessagingTests.testAnAppNoticeNeedsNoSourceTab`: a grok tab gets the prefixed text.
- [ ] **Step 2: Run** `FD_TEST_FILTER=DeliveryPlannerTests,AgentVocabularyGuardTests ./scripts/test-logic.sh` and `FD_TEST_FILTER=IntakeDeliveryTests,IntakeServiceTests,PeerMessagingTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `IntakeLifecycleServiceTests,IntakeServiceReviewEditTests,PlanningRenderTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): release notices go to the tab or the task, not mail"`.

### Task 11: Enable, Set Up and Remove use Flight Deck's hooks (group 2, depends on 4 and 5)

**Files:**
- Modify: `Sources/FlightDeck/Flywheel/FlywheelSetup.swift`, `FlywheelProjectProbe.swift`, `FlywheelEnablePrompt.swift` (:15-84), `FlightControl/Swarm/FlightControlDisable.swift` (`FlightControlRepoRemoval`), `ProjectHeaderRow.swift` (:268, :353, :438)
- Test: `FlywheelSetupTests.swift`, `FlywheelInitializeTests.swift`, `FlywheelProjectProbeTests.swift`, `FlywheelEnableFlowTests.swift`, `FlightControlDisableTests.swift`, with real temp repositories. `ObserveServiceWiringTests.swift:79` and `IntakeLifecycleServiceTests.swift:275` need the new init

**Interfaces:**
```swift
struct FlywheelStatus: Equatable { var hasBeads: Bool; var guardInstalled: Bool; var beadsSyncHooksInstalled: Bool
    var isFlywheelProject: Bool { hasBeads } }                       // hasAgentMailMarker is gone
struct FlywheelSetup { init(runner: FlywheelProcessRunner, brPath: String, hooks: @escaping (URL) -> RepoHooks = RepoHooks.init(project:)) }
```
- The probe asks `RepoHooks.status()` (which runs git) only when `.beads` exists.
- `enable` applies `HookPlan.make(facts, mode: .install)`, then task sync in the in-place layout only. `initialize` loses `discovery-init`. `remove` applies `.remove`.
- Text: "Agent Mail commit guard" becomes "commit guard"; "file reservations" becomes "file locks".

- [ ] **Step 1: Write failing tests.**
  - `testEnableInstallsTheGuardWithoutRunningAnything`: the runner records no calls, and a commit in the temp repository runs the guard script.
  - `testEnableKeepsAnExistingHook`: the user's `pre-commit` still runs.
  - `testAYamlAloneIsNotAFlightControlProject`, `testTheProbeFollowsHooksPath`.
  - `testRemovePutsTheHooksBack`: the hooks folder is byte-identical to before Enable.
- [ ] **Step 2: Run** `FD_TEST_FILTER=FlywheelSetupTests,FlywheelInitializeTests,FlywheelProjectProbeTests,FlywheelEnableFlowTests,FlightControlDisableTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `FlywheelEnablementTests,TerminologyGuardTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): Enable and Remove manage Flight Deck's own guard"`.

### Task 12: Locks go live in the app (group 3, depends on 7–11)

**Files:**
- Modify: `Sources/FlightDeck/SessionStore.swift` (`launchEnvironment` :3716, `useSwarmService` :3005, `turnOffFlightControl` :4698), `Fleet/FleetService.swift` (the Task 6 stub), `SessionModel.swift`, `SessionPersistence.swift`, `FlightControl/Swarm/SwarmSpawner.swift`, `FlightControl/Swarm/FlightControlDisable.swift` (`FlightControlOff`)
- Test: `Tests/FlightDeckTests/FlightControlL3/Locks/LockWiringTests.swift` (new), `ControlLaunchEnvironmentTests.swift`, `SessionPersistenceTests.swift`, `FlightControlDisableTests.swift`

**Interfaces:**
```swift
private(set) lazy var lockService: LockService          // SessionStore; store under resolvedSwarmsRoot
var swarmAgent: Bool                                    // Session; persisted as optional `swarmAgent`, absent = false
func createSession(…, swarmAgent: Bool = false)         // StoreSwarmSpawner.live passes true
// FlightControlOff: `backend` is replaced by `releaseLocks: (String) -> Int`; Report.released becomes Report.locksFreed: Int
```
- `Inputs.managed`: `swarmService.agentRecord(session)` with a task, in a record not `.stopped`.
- `Inputs.denied`: `swarmService.recordSignals([.guardBlock(block)], session:)`, so Contested lights up.
- `service.reservationsLookup` returns `lockService.held(project:)`.
- `intakeService.releaseTaskLocks` calls `lockService.releaseAll(task:project:reason:)`.

- [ ] **Step 1: Write failing tests.**
  - `LockWiringTests.testTheSocketAnswersAnEditFromASwarmAgent`: over a real control socket, the first agent gets `ok`, the second `held`, a hand-run tab `unmanaged`.
  - `testADenialMarksTheRowContested`: `swarmService.contest(for: b)?.holder == "CopperDuck"`.
  - `testACodexThreadIsResolvedToItsTab`.
  - `ControlLaunchEnvironmentTests.testOnlyASwarmTabIsMarked`: `FLIGHT_DECK_SWARM` is `"1"` after `swarmAgent: true`, survives a save and restore, and is absent elsewhere.
  - `FlightControlDisableTests.testTurnOffFreesTheProjectsLocks`: `locksFreed == 2`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LockWiringTests,ControlLaunchEnvironmentTests,SessionPersistenceTests,FlightControlDisableTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `FleetServiceTests,StoreSwarmSpawnerTests,OutputSignalWiringTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): the app answers lock requests"`.

### Task 13: Leases (group 3, depends on 3)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Swarm/LeaseKeeper.swift` (with `LeaseStore`: `leases.json`, `{"v":1,…}`, moved aside like `SwarmStore`)
- Modify: `Swarm/SwarmController.swift` (add `reclaim`), `SwarmService.swift`, `SwarmReconciler.swift:334-341`, `FlightControlComposition.swift` (build it in `attach`), `Sources/IntakeKit/FlightControl/Swarm/SwarmRecord.swift:298` (log kind `reclaim`), `HolderHealth.swift` (delete `classify`)
- Test: `LeaseKeeperTests.swift`, `SwarmReclaimTests.swift` (new), `SwarmReconcilerTests.swift`; delete `HolderHealthTests.swift`

**Interfaces:**
```swift
@MainActor final class LeaseKeeper {
    struct Leased: Equatable { var session: UUID; var swarm: UUID; var project: String; var task: String; var agentName: String }
    struct Inputs { var leased: () -> [Leased]; var reading: (Leased) -> LeaseReading; var nudge: (Leased) -> Void
        var alert: (Leased, String) -> Void; var reclaim: (Leased, String) async -> Void }
    init(inputs: Inputs, store: LeaseStore, clock: WatchClock?, now: @escaping () -> Date = Date.init)
    func clockTick(); func tick() async                 // every 20 s
    func health(_ session: UUID) -> HolderHealth }
// SwarmController: br must still show the task in progress under this agent. The tab is kept, and the agent is never reused.
@discardableResult func reclaim(session: UUID, reason: String, left: [String]) async -> Bool
// SwarmService
var leaseHealth: ((UUID) -> HolderHealth)?              // the reconciler's `view` reads this; nil = live
```
- **Leased:** `.working` agents with a task in every swarm not `.stopped`, Run Ready Tasks included.
- **Dead process:** a Claude tab with no status that **this run has seen alive**. Other agents: never.
- **Exempt:** `signals[session]?.blocked` is set; `isHandingOff`; or the tab's API error is a rate limit, or its account is `.overHard`, until `resetsAt` (5 hours after first seen if there is none).
- **Transcript:** the modification date of `service.transcriptURL(session)`.
- **Nudge text:** `"Flight Deck: you hold task <id> and have been quiet for 15 minutes. Carry on. If you are done, commit and run `br close <id>`. If you are stuck, write one line that starts with BLOCKED:."`
- **Alert:** `store.notifier`, once per stall: `"<agent> stopped making progress"`.
- **Reclaim comment:** `"Returned by Flight Deck: <agent> was <reason>. Its tab is still open."`, plus the `left` paths as possible uncommitted work. Task 14 fills `left`.
- **Saves:** when a verdict changes, otherwise at most every 60 s.
- Orphan claims (no tab) keep Phase 1's 10-minute rule.

- [ ] **Step 1: Write failing tests.**
  - `LeaseKeeperTests.testTheLadderNudgesAlertsAndReclaimsOnce`: one nudge, one alert, one reclaim.
  - `testARestartOrASleepingMacExpiresNobody`: silent 3,500 s, rebuild from the store 8 hours later: nothing for 120 s, then reclaim only after 100 more counted seconds. An 8-hour gap with no restart counts 60 s.
  - `testABlockedLimitedOrHandedOffAgentIsExempt`.
  - `testARunReadyTasksAgentIsLeasedAndAStoppedSwarmsIsNot`.
  - `testAClaudeNeverSeenAliveIsNotDead`.
  - `SwarmReclaimTests.testAReclaimReturnsTheTaskAndKeepsTheTab`: `returned == ["t1"]`, the lease is released **once**, the agent is `.done` with `excludedFromReuse`, and the log has `.reclaim`.
  - `testATaskSomeoneElseTookIsNotReturned`, `testAnUnreadableTaskIsNotReturned`.
  - `SwarmReconcilerTests`: idle for 10 minutes is **not** Stalled; a lease stalled at 30 is.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LeaseKeeperTests,SwarmReclaimTests,SwarmReconcilerTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus every class in `rg -l 'class Swarm.*Tests' Tests/FlightDeckTests`, and `FD_TEST_FILTER=SwarmRecordTests,LeasePolicyTests ./scripts/test-logic.sh`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): leases nudge, stall and return silent agents' tasks"`.

### Task 14: Locks follow the claim (group 4, depends on 12 and 13)

**Files:**
- Modify: `Swarm/SwarmController.swift` (:100-111, :366, :531, :580, :607, :629, :742), `SwarmService.swift`, `SwarmBackend.swift` (drop `releaseReservations` and `amPath`), `Usage/HandoffDriver.swift:187-215`, `Usage/HandoffHost.swift` (rename `BrAmHandoffCommands` to `BrHandoffCommands`), `FlightControlComposition.swift`
- Modify: `Sources/IntakeKit/FlightControl/Swarm/TaskPrompt.swift:40`, `HandoffPrompt.swift:22-28`, and `FlightControl/ContractValues.swift:191` (`HandoffRequest` drops `reservationsUnknown`)
- Test: `SwarmLockReleaseTests.swift` (new), `SwarmTestSupport.swift`, `BrSwarmBackendTests.swift`, `SwarmControllerReuseTests.swift`, `SwarmNeedReleaseTests.swift`, `FakeHandoffHost.swift`, `HandoffDriverTests.swift`, `HandoffHostTests.swift`, `HandoffPromptTests.swift`, `HandoffReservationsTests.swift`, `TaskPromptTests.swift`

**Interfaces:**
```swift
@MainActor protocol SwarmLocks: AnyObject {               // LockService conforms
    func releaseAll(session: UUID, reason: String)
    func releaseAll(task: String, project: String, reason: String)
    func paths(heldBy session: UUID) -> [String]
    func carry(from old: UUID, to holder: LockHolder) }
// SwarmService: weak var locks: SwarmLocks?   — set in FlightControlComposition.attach; controllers read it through Dependencies
// HandoffHost: releaseReservations(of:project:) becomes carryLocks(from: SessionRef, to: SessionRef, task: TaskRef)
```

| Event | Locks |
|---|---|
| Closed, reopened or taken over | `releaseAll(task:)` |
| Need release, prompt failed, late claim, restart give-back, reuse, reclaim | `releaseAll(session:)` |
| Hand-off worked | carried, replacing `HandoffDriver:215` |
| Hand-off failed, or the swarm stopped or was relaunched | kept |
| Tab closed | the sweep's 2 minutes |

- **`TaskPrompt`,** replacing the Agent Mail line: `"Flight Deck locks each file when you first edit it and frees it when you commit it. If an edit is refused, another agent is in that file: the message says who, and what to do. Commit small and often, and name your files: git commit -m \"…\" -- <files>."`
- **`HandoffPrompt`:** held files: `"Flight Deck moved its file locks to you. These files may hold uncommitted work: …"`. None held: no line.

- [ ] **Step 1: Write failing tests.**
  - `SwarmLockReleaseTests.testEveryWayATaskEndsFreesItsLocks`: one case per row above.
  - `testAStopThenRelaunchKeepsTheLocks`.
  - `HandoffDriverTests.testAHandOffCarriesTheLocks` and `testAFailedHandOffKeepsTheLocks`.
  - `TaskPromptTests.testThePromptDoesNotNameAgentMail`: and the result is under `budget`.
  - `SwarmReclaimTests` gains: the comment lists `paths(heldBy:)`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=SwarmLockReleaseTests,HandoffDriverTests,HandoffHostTests,HandoffPromptTests,HandoffReservationsTests,TaskPromptTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus every swarm class and `SwarmEndToEndTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): locks end, move or stay with the claim"`.

### Task 15: Observe reads tabs and locks (group 4, depends on 12)

**Files:**
- Modify: `Flywheel/Observe/FlywheelReadCommands.swift` (drop `agents`, `reservations`, `events`, `ReservationRows`, `AgentMailTime`), `FlywheelWatcher.swift`, `FlywheelObserveService.swift`, `Swarm/ObserveEnrichment.swift`, `SessionStore.swift` (:2838-2860, `observeService`)
- Modify: `Sources/IntakeKit/FlightControl/Swarm/AgentOutputSignal.swift` (drop the guard-text scan; `GuardBlock` stays), `ContestedRelation.swift:66-74`
- Delete: `ReservationsReadTests.swift` and the fixtures `am-reservations-held.json`, `am-doctor-locks.json`, `guard-block.txt`
- Test: `FlywheelWatcherTests.swift`, `FlywheelObserveServiceTests.swift`, `ObserveServiceWiringTests.swift`, `FlywheelReadCommandsTests.swift`, `ObserveEnrichmentTests.swift`, `StoreObserveEnrichTests.swift`, `OutputSignalWiringTests.swift`, `AgentOutputSignalTests.swift`, `ContestedRelationTests.swift`

**Interfaces:**
```swift
struct LocalLanes: Equatable, Sendable { var agents: [FlywheelReadCommands.RawAgent]; var reservations: [FlywheelReadCommands.RawReservation] }
// FlywheelObserveService
var localLanes: (String) -> LocalLanes                          // SessionStore: flywheelAgents(inProject:), lockService.held
var onLocalLanesChanged: (([String: FlywheelProjection]) -> Void)?   // notifier only, never the swarm
```
- `FlywheelWatcher.drain()` compares `localLanes` with the last it sent. If only they changed, it sends the last `br` lanes with the new local ones, at most every 2 s, **running no process**. Locks change many times a minute, and `onProjectionsChanged` makes the swarm read `br`.
- A contest needs a lock that still covers its file, so it clears when the file is freed.

- [ ] **Step 1: Write failing tests.**
  - `FlywheelWatcherTests.testALockChangeRedrawsWithoutRunningBr`: the runner's call count does not move, and the snapshot has the new lock.
  - `testLockChangesAreAtMostOnePerTwoSeconds`.
  - `ObserveServiceWiringTests.testEveryFlightControlTabHasARow`, `testTheFilesLaneShowsHeldAndWaiting`: A holds `a.swift`, B was denied. A's row holds it and B's waits on it.
  - `testALockChangeNeverReachesTheSwarm`: `onProjectionsChanged` is not called.
  - `ContestedRelationTests.testAFreedFileIsNoLongerContested`.
  - `AgentOutputSignalTests.testGuardTextInATranscriptIsNotASignal`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=AgentOutputSignalTests,ContestedRelationTests ./scripts/test-logic.sh` and `FD_TEST_FILTER=FlywheelWatcherTests,FlywheelObserveServiceTests,ObserveServiceWiringTests,FlywheelReadCommandsTests,ObserveEnrichmentTests,StoreObserveEnrichTests,OutputSignalWiringTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `FlywheelNotifierTests,FlywheelNotifierLightUpTests,ObserveDrawerModelTests,FlywheelProjectionTests`, unedited: they prove no visible change. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): Observe reads tabs and the lock table"`.

### Task 16: The cutover (group 5, depends on 5, 8, 10 and 12)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/HookCutover.swift`
- Modify: `Sources/FlightDeck/FlightDeckApp.swift` (after `startSwarmReconciler()`, :586), `Sources/FlightDeckCLI/LockCommand.swift`, `CLIArguments.swift`, `CLIHelp.swift`, `Sources/FlightDeckTool/main.swift`
- Test: `HookCutoverTests.swift` (new), `LockCLITests.swift`

**Interfaces:**
```swift
@MainActor final class HookCutover {       // <state dir>/am-cutover/: state.json {"v":1,"done":[…],"finished":bool}, report.txt, backup/<n>/…
    static func shouldRun(debug: Bool, testing: Bool, resetState: Bool, defaults: UserDefaults) -> Bool
    init(root: URL, projects: @escaping () -> [String], hooks: @escaping (URL) -> RepoHooks,
         agents: @escaping () -> [UUID], notify: @escaping (UUID, String) async -> Bool)
    func run() async -> [String] }         // report lines; the file work is off the main actor
```
`flightdeck lock cutover --dry-run [PATH…]` runs entirely in the CLI, so the new build's CLI works while the old app is running. With no PATH it reads the enabled projects from the app's preferences (`dev.flightdeck.FlightDeck`, `preferences.v1`). It writes nothing. Without `--dry-run` it exits 2 and says the app does this at launch.

- `defaults write dev.flightdeck.FlightDeck FlightDeckHookCutover -bool NO` stops it running.
- One repository is done once, keyed by its common git dir. One project's failure does not stop the next: it is reported, and tried again at the next launch.
- **Notice,** once, only to agents that hold a task in a live swarm, so idle hand-run tabs are not woken: `"Flight Deck now locks files for you as you edit them. Stop using Agent Mail: no reservations and no mail, whatever your earlier instructions say. Commit your own files by name."`
- **Report:** every step; and what it left: the `am` program and its store, each `.agent-mail.yaml`, and each project whose `AGENTS.md` still names Agent Mail.

- [ ] **Step 1: Write failing tests** (temp repositories shaped like A–E).
  - `testItRunsOnlyInARealReleaseLaunch`: `shouldRun` for every combination.
  - `testItRunsOnceAndResumesAfterAnInterruption`: stop after two projects; the next run does three.
  - `testOneBrokenProjectDoesNotStopTheOthers`.
  - `testOnlyAgentsHoldingATaskAreTold`, and once across two launches.
  - `testItNeverRunsAm`: a stub `am` first on `PATH` logs nothing.
  - `LockCLITests.testADryRunChangesNothing`: every file's bytes and dates, and `git config -l`, are the same before and after. The output equals `HookPlan` lines under each project's path.
- [ ] **Step 2: Run** `FD_TEST_FILTER=HookCutoverTests,LockCLITests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): one-time cutover of git hooks from Agent Mail"`.

### Task 17: The last traces of `am` (group 5, depends on 14 and 15)

**Files:**
- Modify: `SwarmService.swift` (`FlywheelToolPaths` keeps `br` only), `FlightControlFixtureBackend.swift`, `scripts/make-flight-control-fixture.py` (drop `AM`; the contested scenario becomes a lock denial), and the comments in `SessionStore.swift`, `SessionModel.swift`, `SessionPersistence.swift`, `PreferencesStore.swift`, `FleetService.swift`, `SwarmController.swift`, `SwarmHost.swift`, `SwarmSpawner.swift`, `UsageService.swift`, `LoginShellPath.swift`, `FlywheelProcessRunner.swift`, `FlywheelError.swift` (drop `guardInstall`)
- Delete: `scripts/flywheel-smoke.sh`
- Create: `Tests/FlightDeckTests/NoAgentMailTests.swift`
- Test: `FixtureBackendTests.swift`, `LoginShellPathTests.swift`

- [ ] **Step 1: Write the failing test.** `NoAgentMailTests.testNothingUsesAgentMail` walks `Sources`, `scripts` and `Resources` (not `*.min.js`), as `TerminologyGuardTests` does. It matches, ignoring case, `agent[-_ ]?mail|amPath|"am"|discovery-init|file_reservations|\bam (guard|macros|mail|agents|reservations)\b`. The only files allowed a match are `Hooks/AgentMailHooks.swift` and `HookCutover.swift`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=NoAgentMailTests,FixtureBackendTests ./scripts/test-unit.sh`. Expected: FAIL, listing each line.
- [ ] **Step 3: Remove each match. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "chore(fc): remove the last Agent Mail code"`.

### Task 18: Docs (group 5, depends on nothing)

**Files:** Modify `docs/superpowers/specs/2026-12-06-flight-control-parallel-intakes-design.md`, `docs/ARCHITECTURE.md`, `docs/FOLLOWUPS.md`, `docs/FLYWHEEL-SMOKE-CHECKLIST.md`

- [ ] **Step 1: The spec.** Add "Amended 2026-12-07 (Phase 2)" under §4 with the changes at the top of this plan. Correct §4's lease and guard tables, its storage, hook and identity paragraphs, and §6's 10-minute idle-holder line.
- [ ] **Step 2: ARCHITECTURE.** Add "Flight Control locks": the table, who is managed, how a lock ends, the edit hook, the guard, leases, hook layouts and the cutover. Rewrite "The delivery ladder" (:3526) and the `br`/`bv`/`am` line (:2910).
- [ ] **Step 3: FOLLOWUPS.** Add "Flight Control parallel intakes, phase 2": shell edits take no lock; OpenCode has only the guard; an agent with a background server left running never goes silent; a tool that resets `core.hooksPath`, or installs hooks into it (`git lfs install`), acts on Flight Deck's folder in A; each file the cutover leaves; `hostd` needs a release, since FleetKit changed. Close the Phase 1 line that says nothing reclaims.
- [ ] **Step 4: Mark the smoke checklist** superseded, and link `LockEndToEndTests`.
- [ ] **Step 5: Commit.** `git add` those four files, then `git commit -m "docs(fc): Flight Deck's own locks, phase 2"`.

### Task 19: Proof, measurement and full gates (group 6, depends on all)

**Files:** Create `Tests/FlightDeckTests/FlightControlL3/Integration/LockEndToEndTests.swift`, `LockHookLatencyTests.swift`

- [ ] **Step 1: Write the spec's proofs.** A temp repository with the real hooks, a real control socket, the built CLI and a `PATH` with no `am`.
  - **Leases:** `testKillingAnAgentFreesItsLocksAndItsTaskIsClaimedAgain` (locks gone by 140 counted seconds; another agent claims the task); `testAClosedTaskHoldsNoLocks`.
  - **No `am`:** `testAFullSwarmRunWithoutAm`: names, edit locks, a refused commit, Contested, a delivery notice and a hand-off that carries a lock. No recorded process is `am`.
  - **No bypass text:** `testTheGuardRefusesASwarmAgentAndAllowsAHandRunTab`: the refused commit's stderr passes the `LockTextTests` word list. The hand-run commit lands and is logged.
- [ ] **Step 2: Measure the hook.** `LockHookLatencyTests` runs the built CLI 100 times against a test app and prints p50, p95 and max.
  - Idle: p50 ≤ **60 ms**, p95 ≤ **150 ms**.
  - Main thread blocked 80% of the time in 50 ms pieces: p95 ≤ **500 ms**.
  - Main thread blocked outright: every run exits 0, the first within **2.5 s**, the rest ≤ **150 ms**.
  - If the idle budget fails, first stop sending this client the fleet snapshot on hello.
- [ ] **Step 3: Run** `FD_TEST_FILTER=LockEndToEndTests,LockHookLatencyTests ./scripts/test-unit.sh`. Expected: PASS. If one fails, fix the owning task's code, not the test. Record the numbers.
- [ ] **Step 4: Full gates.**
  - `./scripts/test-logic.sh`; `./scripts/test-unit.sh`; `scripts/test-ios.sh`. Expected: only the known failures.
  - Expected: no output but `AgentMailHooks.swift` and `HookCutover.swift` from
    ```bash
    rg -n -i 'amPath|"am"|discovery-init|agent[-_ ]?mail|AGENT_MAIL_|file_reservations|am (macros|guard) ' Sources scripts Resources -g '!*.min.js'
    ```
  - The leak hook passes on `git diff master` and on `git log master..HEAD --format=%B`, and `git log master..HEAD --format=%B | rg -i 'co-authored-by'` prints nothing.
- [ ] **Step 5: Commit** both files: `git commit -m "test(fc): locks, leases and the guard end to end, with hook latency"`.
- [ ] **Step 6: The dry run, last before shipping.** Build Release, do not install it, and run its CLI: `flightdeck lock cutover --dry-run`, against the real projects. It must change nothing: compare `git status` and `git config -l` before and after. **Show the maintainer the whole output.** Do not install until they have seen it. Keep the output out of the repository.
- [ ] **Step 7: After it is installed.** Read `am-cutover/report.txt`. In A, `git hook run pre-commit` must run the secret scan. In C, `git hook run pre-push -- origin <url> </dev/null` must run LFS. Neither commits or pushes anything. Time 50 live edit hooks against Step 2's budget, and report the numbers.

---

## Deferred

| §4 says | Why not now |
|---|---|
| Lock the task's footprint at claim; tell the agent what it holds | Footprints are Phase 4 |
| Landing locks; a merge made under one | The integrator is Phase 3 |
| Two lanes may edit one path | Every swarm is on main until Phase 3. Locks already carry a lane, and are keyed by checkout |
| `stack:` tokens | `lock add stack:db` works by hand. Nothing takes one by itself until Phase 3 |
| The coordinator is told of a conflict at once | Phase 4. Contested shows it today |
| OpenCode stopped before an edit | No logged swarm used it. The guard covers it |
| Commits and task comments count as progress | Both show up in the transcript, which does count |
| Messages threaded by task | Peer messages have no thread field. Notices name the task |
| A single-instance lock for the whole app | Only the lock table needs it here |
