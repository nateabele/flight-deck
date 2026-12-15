# Flight Control Parallel Intakes, Phase 3: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

## Changes from the spec (please check)

**What you will notice**

1. **A project needs a one-time setup before its intakes get separate branches:** which ignored files to copy into a new worktree, and the test command that decides whether a branch may land. Flight Deck proposes both and you approve them once. **Until then, a second intake shares main, as it does today,** and the intake card says so. Waiting for the setup instead could leave released work idle overnight.
2. **The test command and the setup command run only after you approve their exact text on this Mac.** They live in a file in the repository, so anyone who can commit could change them. A changed command asks again. Landings wait until you answer.
3. **When a wave closes, the branch finishes what is already running, starts nothing new, then lands.** Tasks from the next wave can already be running, because a task starts when its own prerequisites close. Landing at once would put half-finished work on main. The cost is some idle agents at the end of each wave.
4. **A failed test run is repeated once, and only what fails both times counts.** Some suites have tests that fail only under load. Main is tested only if the branch fails twice, so a clean landing costs one run and a failing one up to three.
5. **The Integrator tab opens when it is first needed:** a merge conflict, or a failed test run. Most landings need no judgment, and then no tab opens. It closes when the project's last branch has landed.

**Faults in the spec that this plan fixes**

6. **A landing never refuses an agent's commit.** As written, landing would wait for an agent to commit a file while its own lock refused that commit. Now a landing stops *new* edits to the files it changes, and an agent already in one of them finishes and commits. This applies only in the main checkout: other branches have their own copies.
7. **The last wave lands before the intake reads Completed.** Today a swarm stops when its last task closes, so the last wave would never have landed.
8. **A swarm that is started again keeps its branch.** Today it would move to main.
9. **No git hook changes.** In a worktree, `br` already uses the main checkout's task store (tested with 0.6.0), and landing always keeps main's `.beads`. So the spec's `FD_LANE` variable is not needed. `BEADS_DB` is still set, as protection.
10. **A task's closing commit is the branch's tip when Flight Deck sees the close,** kept in Flight Deck's own file. `br` has nowhere to store it. The tip can only be later than the real commit, never earlier.
11. **Landing uses safer git options than the spec's.** A plain fast-forward can overwrite an ignored file, leave conflict markers in a file you are editing (with git's autostash on), or move the wrong branch.
12. **Main moving during a test run costs a retry only if the new commits touch the landing's files.** Agents on main commit all the time. Otherwise the merge is rebuilt and not tested again, as the spec says.

**Left out:** a separate stack for *selected* branches only (shared, or one per branch, are both built); a project-wide agent cap; Retry on the phone. Footprints and the coordinator are Phase 4, so until then two branches that change the same file meet at landing.

---

**Goal:** Two or more intakes in one project run at once without sharing a checkout. Each later intake works on its own branch in its own worktree, and Flight Deck brings every finished wave to main through the project's tests.

**Architecture:**
- **IntakeKit (pure, logic lane):** lane settings and names, the landing state machine, the gate verdict, landing holds in the lock table, and the Integrator's prompts.
- **App:** `LaneKeeper` makes and removes worktrees. `LandingService` runs one landing at a time per project. `GateRunner` runs the test command so that it outlives an app restart. `LaneVisibility` answers whether a prerequisite's code is in a checkout. `LandingAgent` owns the Integrator tab. `LockService` gains a scope per lane.
- **Wire:** one local request, `landing.request`, and one optional field on `WireSwarm`.

**Tech Stack:** Swift 6, SwiftUI, XCTest, git 2.50, POSIX sh, `br` 0.6.0, FleetKit wire.

**Spec:** `docs/superpowers/specs/2026-12-06-flight-control-parallel-intakes-design.md` (§1 "Ready means ready in this checkout", §2, §3, §6, §7)

## Global Constraints

**Lanes**
- A swarm takes main when no other swarm in the project is live (any state but `stopped`). Otherwise it takes a branch, if the project is set up for lanes. A lane never changes, and a relaunch for the same intake keeps it.
- Branch `fc/<slug>-<id8>`; worktree `<repo-parent>/<repo-name>.fc/<slug>-<id8>`; landing worktree `<repo-parent>/<repo-name>.fc/_landing`. `slug` is at most 32 characters of `[a-z0-9-]`; `id8` is the first 8 hex digits of the intake id.
- **Never copied into a worktree:** `.beads`, `.git`, or anything inside them. A copied `beads.db` would silently become a second task store.
- Copies are APFS clones, never links: a link to an ignored folder shows as untracked.
- A lane's agents share its checkout and its edit locks. `_landing` is never a lock scope.

**Git**
- Landing updates main only with `git merge --ff-only --no-autostash --no-overwrite-ignore <M>`, in the main checkout, after `git symbolic-ref --short HEAD` names the recorded main branch.
- **Building M,** in `_landing`, exactly:
  ```
  git checkout -q -f --detach <main> && git clean -fdq
  git merge --no-ff --no-commit <lane>       # exit 1 = conflicts
  git reset -q <main> -- .beads && git clean -fdq -- .beads && git checkout-index -fa
  git diff --name-only --diff-filter=U       # any path: the Integrator
  git commit -m "Merge <branch>: <intake title>, wave <n>"
  git diff --quiet <main> HEAD -- .beads     # must pass before landing
  ```
- No code path runs `reset --hard`, `stash`, `clean` or `checkout` in the main checkout or in a lane. Nothing is ever pushed.
- A worktree or branch with uncommitted work, or with commits not on main, is never removed.

**Timing**
- Reconciler and landing pass: every **20 s**. One landing at a time per project, oldest closed wave first.
- A landing hold lasts at most **30 min**, then is released and tried again when the files are clean.
- Main-lane agents in the way are messaged after **5 min**, once each. The user is told at **30 min**, or at once for a file no agent holds.
- Gate limit: **3 h**. Attempts: **3** gate runs repeated because main changed the landing's files, then it halts. At most **10** rebuilds in a row without a gate.
- The Integrator, idle with an open request: one nudge at **15 min**; at **30 min** the landing halts and asks the user.

**Carried over**
- **Terminology:** user-facing text says "task", "agent", "Flight Control", "branch" and "Landing"; never "bead", "seat" or "flywheel" (`TerminologyGuardTests`). "Lane" is for code and logs. Code types use `Landing` or `Lane`, never `Integrator`, which is a planning role.
- **No way around:** no message an agent reads may name a bypass.
- **Wire:** older phones keep working. New fields are optional. Unknown strings degrade.
- **Persistence:** every new stored field decodes with `decodeIfPresent`. `SwarmRecord.init(from:)` and `ProjectSettings` are hand-written: a field missing there is lost on load.
- **Leak hook:** no private project, person or absolute home path in code, docs or commits. The Flight Control projects are A–E.
- **Commits:** no Co-Authored-By or Claude trailer. `git add` explicit paths. Never push. Commit only in your own worktree.
- **Load-bearing files:** run `fdindex impact <file>` before editing `SessionStore.swift`, `FleetService.swift`, `SwarmController.swift`, `SwarmService.swift`, `SwarmReconciler.swift`, `LockService.swift`, `Frames.swift` and `TimelineFrames.swift`.
- **Search** with `rg` or `fdindex`, never grep.

**Tests**
- Logic lane: `FD_TEST_FILTER=<Class,…> ./scripts/test-logic.sh`.
- App tests: `FD_TEST_FILTER=<Class,…> ./scripts/test-unit.sh`, on the UI-test Mac. While it is offline, run window-free classes here with `FD_TEST_LOCAL=1`, and record what is still owed.
- Phone: `FD_IOS_ONLY=<Class,…> scripts/test-ios.sh`.
- Every git test uses real git in a temporary repository with its own `HOME`.

## Review Focus

1. **A landing loses someone's uncommitted work.** Pinned by `LandingGitTests.testAnEditMadeDuringTheLandingSurvives` and `testAnIgnoredFileIsNotOverwritten` (Task 4).
2. **A landing and an agent wait for each other forever.** Pinned by `LandingHoldTests.testAnAgentInAHeldFileCanStillEditAndCommit` and `testWaitingForALandingThatWaitsForYouIsRefused` (Task 6).
3. **An app swap in the middle of a landing lands twice, or never.** Pinned by `LandingServiceTests.testARestartAtEveryStageEndsWithOneLanding` (Task 15).
4. **Finished work stays on a branch while the intake reads Completed.** Pinned by `LandingServiceTests.testTheLastWaveLandsBeforeTheSwarmFinishes` (Task 15).
5. **A branch is blamed for a failure that main already had, or for a flaky test.** Pinned by `GateJudgeTests` (Task 5).

## Parallel groups

Each task runs in its own worktree from the tip of `feat/fc-lanes`. Merge a group before starting the next. Inside a group, no two tasks edit the same file. **Bold** files are the shared hot ones.

| Group | Task | Depends on | Files it owns |
|---|---|---|---|
| 1 | 1 Probes and UI-test repairs | – | a note, the fixture script, `SwarmUITests` |
| 1 | 2 Lane settings | – | new `IntakeKit/FlightControl/Lanes/` files, `ProjectSettings` |
| 1 | 3 Worktrees | – | new `LaneWorktree.swift` |
| 1 | 4 Landing git | – | new `LandingGit.swift` |
| 1 | 5 Landing rules | – | new `IntakeKit/FlightControl/Landing/` files |
| 1 | 6 Landing holds | – | `LockTable`, `LockWaits`, `LockText` |
| 1 | 7 Gate runner | – | new `GateRunner.swift` |
| 1 | 8 Wire | – | **Frames**, `TimelineFrames`, `SwarmWireTypes`, **FleetService**, `ControlScope`, `CLIRunner`, `RawHelp` |
| 2 | 9 Locks per lane | 6 | **LockService**, `LockStore`, `CheckoutGit` |
| 2 | 10 Tabs in a lane | 1 | **SessionStore**, `SessionModel`, `SessionPersistence`, `SwarmSpawner`, `TaskPrompt`, `HandoffPrompt`, `HandoffHost`, `ClaudeFolderTrust` |
| 2 | 11 Code has arrived | 4 | new `LaneVisibility.swift`, `ReconcilePlanner` |
| 2 | 12 CLI | 8 | `FlightDeckCLI/*` |
| 3 | 13 Swarms take lanes | 2, 3, 9–11 | **SwarmRecord**, **SwarmService**, **SwarmController**, `SwarmReconciler`, **SessionStore** |
| 3 | 14 Integrator | 5, 8, 10 | new `LandingAgent.swift`, `LandingPrompt.swift` |
| 4 | 15 Landing service | 4–7, 13, 14 | new `LandingService.swift`, `FlightControlComposition`, `SwarmBackend`, **FleetService** |
| 5 | 16 Mac screens | 13–15 | `IntakeDisplayStatus`, settings tab, `IntakeSwarmSlot`, `SwarmAnnotations`, pill, rail |
| 5 | 17 Phone screens | 8 | `FlightDeckMobile/*` |
| 5 | 18 Docs | – | `docs/*` |
| 6 | 19 Verification | all | new test files only |

If the API-error retry branch reaches master first, merge master before Group 1. It touches `SessionStore.swift` and `SwarmAnnotations.swift`, and it carries the fix that lets `.` find a project opened through a symlink.

---

### Task 0: Worktree setup (no commit, once per worktree)

- [ ] **Step 1:** Copy the ignored build inputs.
  ```bash
  M=$(git worktree list --porcelain | sed -n '1s/^worktree //p'); W=$(git rev-parse --show-toplevel)
  cp -c "$M/scripts/local.env" "$W/scripts/local.env"
  mkdir -p "$W/build" && cp -Rc "$M/build/hostd-release" "$W/build/"
  for d in fd-abduco-artifacts boringssl-artifacts ghostty-artifacts fdindex-artifacts; do cp -Rc "$M/vendor/$d" "$W/vendor/"; done
  ```
- [ ] **Step 2:** Run `xcodegen generate`, then `FD_TEST_FILTER=SwarmRecordTests,LockTableTests ./scripts/test-logic.sh`. Expected: PASS. If it fails, stop and report.

### Task 1: Probes and UI-test repairs (group 1, depends on nothing)

**Files:**
- Create: `docs/superpowers/notes/2026-12-15-lane-probes.md`
- Modify: `scripts/make-flight-control-fixture.py`, `UITests/SwarmUITests.swift`

Probe rules: temporary repositories only, no model turn, no change to a real config file, and **never copy, link or move an auth file**. Record what cannot be answered that way as unverified, and use its fallback.

- [ ] **Step 1: Folder trust.** For Claude, Codex, Grok and agy: does a new worktree of a trusted repository show the trust screen, and which path is recorded as trusted? Fallback: Task 10's trust carry covers Claude; any other agent's tab shows "waiting: folder trust", as today.
- [ ] **Step 2: Codex and OpenCode.** In a linked worktree, does a command that the agent runs see `BEADS_DB`? Does `br where` name the main store without it? Fallback: none needed if the second answer is yes.
- [ ] **Step 3: Repair the hand-off fixture.** `returnLostTasks` takes the seeded agent's task, because the seed has no sign of a turn. Add `"turnSeen": True` to the seeded working agent.
- [ ] **Step 4: Covered menus.** `menu()` in `SwarmUITests` fails with the covering window's bundle id when the element is covered, as `clickUnlessCovered` does. Add `org.herf.Flux` to that helper's list. (The "regex" crash was XCTest reading another app's update window.)
- [ ] **Step 5: Run** `./scripts/test-ui-flight-control.sh` once, when the UI-test Mac is online with a clear screen. Expected: the hand-off test finds `fx-a · tests`. The right-click test then reaches its older failure, where the chips list is empty. Find that root cause and fix it here if it is in the test or the fixture. If it is in the app, record it in the note and report it.
- [ ] **Step 6: Commit** the three files: `git commit -m "test(fc): the hand-off fixture shows a turn; a covered menu says what covers it"`.

### Task 2: Lane settings (group 1, depends on nothing)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Lanes/LaneSettings.swift`, `LaneProposal.swift`, `LaneNames.swift`
- Modify: `Sources/FlightDeck/Preferences/ProjectSettings.swift`
- Test: `Tests/IntakeKitTests/FlightControlL3/Lanes/LaneSettingsTests.swift`, `LaneProposalTests.swift`, `LaneNamesTests.swift`; `ProjectSettingsTests.swift`

**Interfaces:**
```swift
public enum LaneStack: String, Codable, Sendable { case shared, perLane }
public struct LaneSettings: Codable, Equatable, Sendable {      // <project>/.flightdeck/lanes.json, {"v":1,…}
    public var copy: [String]             // checkout-relative paths or globs
    public var setup: String?             // run once in a new worktree
    public var gate: String               // "" = not chosen yet
    public var failurePattern: String?    // a regex; group 1 of each matching log line names one failure
    public var stack: LaneStack; public var stackName: String?
    public var commandDigest: String { get } }                  // SHA-256 of setup and gate, length-prefixed
public enum LaneSettingsLoad: Equatable, Sendable { case missing, loaded(LaneSettings), invalid(String) }
public struct LaneSettingsStore: Sendable { public init(); public func load(project: URL) -> LaneSettingsLoad; public func save(_ s: LaneSettings, project: URL) throws }
public enum LaneReadiness: Equatable, Sendable { case ready(LaneSettings), notSetUp, needsApproval(LaneSettings), invalid(String)
    public static func of(_ load: LaneSettingsLoad, approved: String?) -> LaneReadiness }
public enum LaneProposal {
    public struct Ignored: Equatable, Sendable { public var path: String; public var bytes: Int64 }
    public static func propose(ignored: [Ignored], files: Set<String>) -> LaneSettings }
public enum LaneNames {
    public static func slug(_ title: String) -> String          // "intake" when nothing is left
    public static func branch(title: String, intake: UUID) -> String
    public static func worktree(checkout: String, title: String, intake: UUID) -> String
    public static func landing(checkout: String) -> String }
// ProjectSettings
var laneCommandsApproved: String?                               // a commandDigest; CodingKeys, init(from:), encode and isEmpty
```
- The store follows `ProjectRoutingStore`: a newer version or a bad file is `.invalid`, and `save` refuses to replace one.
- **Proposal.** Copy: ignored paths under 500 MB. Never `.beads`, `.git`, `node_modules`, `DerivedData`, `target`, `.build`, `build`, `dist`, `_build`, `deps`, `.venv`, `__pycache__`, `*.log` or `.DS_Store`. Exception: `build/<child>` is proposed when a tracked file under `scripts/` names it. Gate, first match: `scripts/test-unit.sh`, `scripts/test.sh`, `Makefile` (`make test`), `mix.exs` (`mix test`), `Cargo.toml` (`cargo test`), `package.json` (`npm test`). Otherwise `""`.
- A saved `copy` entry that names `.beads` or `.git`, starts with `/` or contains `..` makes the load `.invalid`.

- [ ] **Step 1: Write failing tests.**
  - `LaneSettingsTests`: round trip; `"v":2` is invalid and is not overwritten; `copy: [".beads/beads.db"]`, `["../x"]` and `["/x"]` are invalid; an empty gate gives `.notSetUp`; a changed gate gives `.needsApproval`; a changed `copy` alone stays `.ready`.
  - `LaneProposalTests`: one assertion per rule above.
  - `LaneNamesTests`: title `"History: über-list & more!"` gives `history-uber-list-more`; 80 characters give at most 32 with no trailing `-`; an emoji-only title gives `intake`; two intakes with one title differ.
  - `ProjectSettingsTests.testTheApprovalSurvivesARoundTrip`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LaneSettingsTests,LaneProposalTests,LaneNamesTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `FD_TEST_FILTER=ProjectSettingsTests ./scripts/test-unit.sh`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): lane settings, what to propose, and the approval of their commands"`.

### Task 3: Worktrees (group 1, depends on nothing)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Lanes/LaneWorktree.swift`
- Test: `Tests/FlightDeckTests/FlightControlL3/Lanes/LaneWorktreeTests.swift` (real git)

**Interfaces:**
```swift
struct LaneWorktree: Sendable {
    enum Failure: Error, Equatable { case pathInUse(String), branchInUse(String), copyFailed(String, why: String), git(String) }
    enum Removal: Equatable { case removed, kept(String) }      // why it was kept
    init(runner: CommandRunner = SystemCommandRunner())
    /// Adds `branch` from `base` at `path`, then clones each `copy` match. Finding its own finished or half-made lane there, it completes it.
    func create(checkout: String, branch: String, path: String, base: String, copy: [String]) async throws
    /// A detached worktree for landings, made once and reused.
    func createLanding(checkout: String, path: String, copy: [String]) async throws
    func remove(checkout: String, branch: String, path: String, main: String) async -> Removal
    func ignored(in checkout: String) async -> [LaneProposal.Ignored] }
```
- A failed copy removes nothing. `create` runs again and completes it. The caller runs the setup command, in a lane and in `_landing` alike.
- `remove` uses `git worktree remove` without `--force`, then `git branch -d`, and only after `merge-base --is-ancestor <branch> <main>` succeeds.

- [ ] **Step 1: Write failing tests.**
  - `testALaneStartsAtMainsTipWithTheIgnoredFiles`: a file, a folder and a glob arrive, and `git status` in the lane is clean.
  - `testTheTaskStoreIsNeverCopied`, also through a glob such as `**/*.db`.
  - `testCreatingTwiceCompletesTheFirst`: delete one copied file, create again, and it is back.
  - `testAFolderThatIsNotOursIsRefused`: `.pathInUse`, with its bytes unchanged.
  - `testALaneWithUncommittedWorkIsKept`, `testALaneWithCommitsNotOnMainIsKept`, `testALandedLaneIsRemoved`.
  - `testARepositoryPathWithSpacesWorks`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LaneWorktreeTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** both files: `git commit -m "feat(fc): a worktree per lane, with the ignored files it needs"`.

### Task 4: Landing git (group 1, depends on nothing)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Landing/LandingGit.swift`
- Test: `Tests/FlightDeckTests/FlightControlL3/Landing/LandingGitTests.swift` (real git)

**Interfaces:**
```swift
struct LandingGit: Sendable {
    enum Merge: Equatable { case built(String), conflicts([String]), nothingToLand, failed(String) }
    enum Landed: Equatable { case landed, mainMoved, inTheWay(String), wrongBranch(String?), failed(String) }   // inTheWay = git's own words
    enum Update: Equatable { case upToDate, updated(String), conflicts([String]), busy(String) }
    init(runner: CommandRunner = SystemCommandRunner())
    func branch(of checkout: String) async -> String?
    func tip(_ ref: String, in checkout: String) async -> String?
    /// true / false; nil = could not tell. An unknown commit is `.some(true)`: it can never arrive, so nothing may wait for it.
    func contains(_ commit: String, in ref: String, checkout: String) async -> Bool?
    func build(main: String, lane: String, message: String, in landing: String) async -> Merge
    func conclude(main: String, lane: String, message: String, in landing: String) async -> Merge     // after the Integrator resolved it
    func changed(from: String, to: String, in checkout: String) async -> Set<String>?                 // both names of a rename, without .beads
    func land(_ merge: String, branch: String, checkout: String) async -> Landed
    /// Main into a lane, without stopping its agents: the merge is built away from the checkout, then fast-forwarded.
    func update(lane worktree: String, branch: String, main: String) async -> Update }
```
- `build` and `land` follow Global Constraints word for word. Exit 128 from the fast-forward is `.mainMoved`; exit 1 is `.inTheWay`.
- `update` fast-forwards when the lane has no commits of its own. Otherwise it uses `git merge-tree --write-tree`, puts main's `.beads` in the result through a temporary `GIT_INDEX_FILE`, makes the commit with `git commit-tree -p <lane> -p <main>`, and runs `git merge --ff-only --no-autostash --no-overwrite-ignore` in the lane. An agent can commit at any moment, and a lane never shows `MERGE_HEAD`.
- `conclude` refuses while any file still has conflict markers or is unmerged.

- [ ] **Step 1: Write failing tests.**
  - `testMainsTasksAlwaysWin`: the lane edits, adds and deletes files in `.beads`, deletes the folder, and conflicts in it. Each time M has two parents and `.beads` equals main's.
  - `testAConflictNamesOnlyTheCodeFiles`, `testConcludeRefusesLeftoverMarkers`, `testALaneAlreadyOnMainHasNothingToLand`.
  - `testAnEditMadeDuringTheLandingSurvives`: unstaged, staged and untracked edits outside M's files. `.landed`, and the bytes are unchanged.
  - `testAnEditToALandingFileIsInTheWay`, with `merge.autostash=true` set too.
  - `testAnIgnoredFileIsNotOverwritten`, `testAnotherBranchInTheMainCheckoutIsNeverMoved`, `testAMovedMainIsToldApartFromADirtyOne`.
  - `testUpdatingALaneKeepsItsAgentsEdits`: with lane commits and with staged edits elsewhere; `MERGE_HEAD` never exists.
  - `testUpdatingALaneThatConflictsChangesNothing`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LandingGitTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** both files: `git commit -m "feat(fc): build a landing, put it on main and bring main back, losing no edits"`.

### Task 5: Landing rules (group 1, depends on nothing)

**Files:**
- Create: `Sources/IntakeKit/FlightControl/Landing/LandingRun.swift`, `LandingPolicy.swift`, `GateJudge.swift`
- Test: `Tests/IntakeKitTests/FlightControlL3/Landing/LandingPolicyTests.swift`, `GateJudgeTests.swift`

**Interfaces:**
```swift
public enum LandingStage: String, Codable, Sendable { case draining, queued, merging, conflict, testing, retesting, testingMain, triage, fixing, waitingForMain, landed, halted }
public struct LandingRun: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID; public var project: String; public var intake: UUID; public var swarm: UUID
    public var title: String; public var branch: String; public var worktree: String; public var wave: Int?
    public var stage: LandingStage; public var since: Date; public var startedAt: Date
    public var laneTip: String?; public var mainTip: String?; public var merge: String?
    public var gates: [UUID]; public var attempts: Int; public var rebuilds: Int
    public var conflicts: [String]; public var failures: [String]; public var fixes: [String]; public var reason: String?
    public var needsYou: Bool { get } }                      // halted, or waiting for a file no agent holds
public enum LandingEvent: Equatable, Sendable {
    case laneQuiet(tip: String), turn(main: String), built(String), conflicted([String]), nothingToLand, resolved(String)
    case tested(GateVerdict), fixAssigned([String]), fixesClosed, notOurs
    case landed, mainMoved(to: String, touchesOurs: Bool), inTheWay(String), retry, failed(String) }
public enum LandingPolicy {
    public static let mostAttempts = 3, mostRebuilds = 10
    public static func next(_ run: LandingRun, _ event: LandingEvent, at: Date) -> LandingRun
    /// Whether a lane with commits main lacks should land now.
    public static func due(ahead: Bool, closedWaves: Set<Int>, landedWaves: Set<Int>, canWork: Bool) -> Bool }
public struct GateResult: Codable, Equatable, Sendable { public var exitCode: Int32; public var failures: Set<String>
    public static func read(exitCode: Int32, log: String, pattern: String?) -> GateResult }
public enum GateVerdict: Equatable, Sendable { case pass, again, testMain, ours([String]), mainIsRed([String]), undecided }
public enum GateJudge { public static func judge(runs: [GateResult], main: GateResult?, pattern: String?) -> GateVerdict }
public enum LandingAsk: Equatable, Sendable { case conflict([String]), failed(logs: [URL], main: URL?, failures: [String], undecided: Bool) }
@MainActor public protocol LandingHelper: AnyObject {     // LandingAgent (Task 14) conforms
    func ask(_ ask: LandingAsk, run: LandingRun) async -> Bool
    func retire(project: String) }
```
- **`due`:** `ahead`, and either a wave closed that has not landed, or the lane cannot work (nothing running, nothing it can start). The second case covers the last wave, fixes, and tasks outside any wave.
- **`judge`,** first match wins:

  | Runs of M | Main | Verdict |
  |---|---|---|
  | The last one exits 0 | – | `pass` |
  | One, red | – | `again` |
  | Two red, with a pattern, sharing no failure, both naming some | – | `pass` (each failure was seen once) |
  | Two red | not run | `testMain` |
  | Two red | green | `ours` (what failed both times) |
  | Two red | red, with a pattern, naming failures on both sides | `ours` (those main lacks), else `mainIsRed` |
  | Two red | red, otherwise | `undecided`: the Integrator reads the logs |

- **Transitions that are not obvious:** `mainMoved(touchesOurs: false)` goes to `merging` with `rebuilds + 1`, and then straight to `waitingForMain` without a test. `touchesOurs: true` adds an attempt and tests again. `fixing` holds no claims. `fixesClosed` goes to `draining` and clears `attempts`, `rebuilds` and `gates`. `notOurs` and `mainIsRed` go to `waitingForMain`. `retry` leaves `halted` for `draining`.

- [ ] **Step 1: Write failing tests.**
  - `LandingPolicyTests`: one test per transition above; `testTheThirdAttemptHalts` with the reason `"main changed the same files 3 times"`; `testEveryStageEndsOrAsks`: every stage has an event that leaves it, or `needsYou` is true.
  - `testDueAtAWaveEndAndAtTheEnd`: wave closed → true; wave already landed and the lane can work → false; nothing ahead → false; cannot work and ahead → true.
  - `GateJudgeTests`: one test per row, and `testAnInvalidPatternNamesNoFailures`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LandingPolicyTests,GateJudgeTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the new folders: `git commit -m "feat(fc): the landing state machine and the gate verdict"`.

### Task 6: Landing holds (group 1, depends on nothing)

**Files:**
- Modify: `Sources/IntakeKit/FlightControl/Locks/LockTable.swift`, `LockWaits.swift`, `LockText.swift`
- Test: `Tests/IntakeKitTests/FlightControlL3/Locks/LandingHoldTests.swift` (new), `LockTableTests.swift`, `LockWaitsTests.swift`, `LockTextTests.swift`

**Interfaces:**
```swift
public struct LandingHold: Codable, Equatable, Sendable { public var run: UUID; public var branch: String; public var paths: Set<String>; public var since: Date }
// LockTable
public private(set) var holds: [LandingHold]                     // init(_ entries: [LockEntry] = [], holds: [LandingHold] = [])
public mutating func hold(_ hold: LandingHold)                   // replaces the same run's
public mutating func endHold(run: UUID) -> LandingHold?
/// The hold that stops a new edit. nil for a token, for a lane other than "main", and for a path the caller already holds.
public func landing(blocking resources: [String], by holder: LockHolder) -> LandingHold?
/// Main-lane entries on the hold's paths: who the landing waits for.
public func inTheWay(of run: UUID) -> [LockEntry]
public enum LockOutcome: Equatable, Sendable { case granted([LockEntry]), held([LockEntry]), landing(LandingHold) }
// LockWaits.deadlock(caller: LockHolder, …): a caller that waits on a hold whose inTheWay names the caller gets its own entries back
// LockText
public static func landing(_ hold: LandingHold, path: String) -> String
```
- **`landing` text, exact:**
  ```
  Flight Deck: <path> is about to change on main: the branch <branch> is landing.
  Do one of these:
  - Commit your own finished work now, naming only your files.
  - Work in another file.
  - Wait for it: flightdeck lock wait ":/<path>"
  ```
- `deadlock` takes the caller's real holder. The invented `"main"` holder goes away.
- `take` and `carry` match an existing entry on session **and** lane.

- [ ] **Step 1: Write failing tests.**
  - `testALandingStopsANewEditOnMainOnly`: lane `"main"` gets `.landing`; lane `"fc/x"` is granted.
  - `testAnAgentInAHeldFileCanStillEditAndCommit`: the holder's retake is `.granted`, and `blocking` (what the commit guard asks) returns nothing because of a hold.
  - `testWaitingForALandingThatWaitsForYouIsRefused`: A holds `a`, the landing holds `a` and `b`, and A waits for `b`. `deadlock` returns A's `a`.
  - `testAHoldIsNeverSettledOrReleasedWithATab`.
  - `LockTableTests.testOneSessionsLocksInTwoLanesAreTwo`.
  - `LockTextTests`: the exact text above, also against the no-bypass word list.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LandingHoldTests,LockTableTests,LockWaitsTests,LockTextTests ./scripts/test-logic.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): a landing stops new edits to its files and never a commit"`.

### Task 7: Gate runner (group 1, depends on nothing)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Landing/GateRunner.swift`
- Test: `Tests/FlightDeckTests/FlightControlL3/Landing/GateRunnerTests.swift`

**Interfaces:**
```swift
@MainActor final class GateRunner {                // <state dir>/gates/<id>/: run.json {pid, startTime, command, cwd, at}, log, exit
    enum State: Equatable { case running, finished(Int32), interrupted, timedOut }
    init(root: URL, shell: String = InfraService.loginShell(), limit: TimeInterval = 10_800, now: @escaping () -> Date = Date.init)
    func start(_ command: String, in directory: String, environment: [String: String]) throws -> UUID
    func state(_ id: UUID) -> State                // reads the files, so it answers for a run an earlier app started
    func log(_ id: UUID) -> URL
    func tail(_ id: UUID, lines: Int) -> String
    func cancel(_ id: UUID)                        // the process group: TERM, then KILL after 10 s
    func sweep(keeping: Set<UUID>)                 // keeps those and the newest 10
    static func environment(base: [String: String], socket: String, shims: String?) -> [String: String] }
```
- `run.json` is written before the spawn. A wrapper writes `exit` by rename after the command ends, so the result needs no live parent. The run has its own process group and is **not** ended when the app quits.
- `running` needs a live pid with the recorded start time. Without that and without `exit`, it is `interrupted`.
- **`environment`** removes `BEADS_DB`, `AGENT_NAME`, `CODEX_THREAD_ID`, the caller token and every `FLIGHT_DECK_*` that names a tab. It sets the control socket and puts the route shims first on `PATH`, as `onOnlineEnvironment` does. A gate that calls `flightdeck run` then works.

- [ ] **Step 1: Write failing tests** (`/bin/sh` commands that finish in under a second unless said).
  - `testTheExitCodeAndTheLogAreKept`, with output on both streams and exit 3.
  - `testASecondRunnerAdoptsARunningGate`: build a new `GateRunner` on the same root while the command sleeps 1 s. It reads `running`, then `finished(0)`.
  - `testARunWhoseProcessIsGoneIsInterrupted`, `testAReusedPidIsNotARunningGate`.
  - `testCancelEndsTheWholeGroup`: the command's own child is gone.
  - `testALongRunTimesOut`, with a limit of 1 s.
  - `testTheGateNeverSeesATabsIdentityOrTheTaskStore`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=GateRunnerTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** both files: `git commit -m "feat(fc): run a project's tests so that an app restart does not lose them"`.

### Task 8: The wire (group 1, depends on nothing)

**Files:**
- Create: `Sources/FleetKit/LandingWire.swift`
- Modify: `Sources/FleetKit/SwarmWireTypes.swift:32`, `TimelineFrames.swift`, `Frames.swift`, `FleetSocketServer.swift`, `FleetConnector.swift`, `PhoneLogs.swift` (:207, :236); `Sources/FlightDeck/Fleet/FleetService.swift` (:757, :788), `ControlScope.swift`; `Sources/FlightDeckCLI/CLIRunner.swift`, `RawHelp.swift`
- Test: `Tests/FleetKitTests/LandingWireTests.swift` (new), `ControlScopeTests.swift`, `CanvasIntakeOwnerTests.swift` (its request count), `FleetServiceTests.swift`

**Interfaces:**
```swift
public struct WireLanding: Codable, Equatable, Sendable { public var stage: String; public var line: String; public var wave: Int?
    public var since: Date; public var needsYou: Bool }
// WireSwarm gains: public var landing: WireLanding?
public struct WireLandingRequest: Codable, Equatable, Sendable {
    public var op: String              // status | log | retry | resolved | blame | file | not-ours
    public var project: String?; public var intake: String?; public var tasks: [String]?; public var title: String?; public var text: String? }
public struct WireLandingReply: Codable, Equatable, Sendable { public var status: String   // ok | refused | none
    public var text: String?; public var landings: [WireLandingRow] }
public struct WireLandingRow: Codable, Equatable, Sendable { public var intake: UUID; public var title: String; public var branch: String
    public var worktree: String; public var landing: WireLanding?; public var log: String? }
case landing(WireLandingRequest)               // FleetRequest, op "landing.request"
case landing(cid: Int, WireLandingReply)       // ServerFrame, tag "landing"
// FleetCapability: landingState
```
- **Scope.** `status`, `log`: any local caller but a planning runner. `retry`: a human, or a session unless `.readOnly`. `resolved`, `blame`, `file`, `not-ours`: only the project's Integrator tab or a human; the service checks which tab that is.
- `FleetService` answers `not_implemented` until Task 15, and `out_of_scope` to a phone.
- **Older phones.** Execution `landing` becomes `executing` without `landingState`, or `blocked` when it needs you. `adapted` must not return early because `executionStates` is present.

- [ ] **Step 1: Write failing tests.** `LandingWireTests`: round trip; an unknown op still decodes; a `WireSwarm` without `landing` decodes. `ControlScopeTests.testLandingScope`: one assertion per cell. `FleetServiceTests.testAPhoneThatDoesNotKnowLandingSeesExecuting`, and `…SeesBlockedWhenItNeedsYou`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LandingWireTests ./scripts/test-logic.sh` and `FD_TEST_FILTER=ControlScopeTests,CanvasIntakeOwnerTests,FleetServiceTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): landing.request and a swarm's landing on the wire"`.

### Task 9: Locks per lane (group 2, depends on 6)

**Files:**
- Modify: `Sources/FlightDeck/FlightControl/Locks/LockService.swift`, `LockStore.swift`, `CheckoutGit.swift`
- Test: `LockServiceTests.swift` (its `FakeGit` gets one dirty list per root), `LockStoreTests.swift`, `LockLaneTests.swift` (new), `LockHookEntryTests.swift`

**Interfaces:**
```swift
struct LaneRoot: Equatable, Hashable { var lane: String; var root: String }      // "main", or the branch name
// LockService.Inputs gains: var lanes: (String) -> [LaneRoot]                   // project → its live branch lanes; main is implied
// LockService.Managed gains: var root: String
func prepare(project: String, root: String)                                       // at spawn and at restore
func hold(_ hold: LandingHold, project: String); func endHold(run: UUID, project: String)
func inTheWay(of run: UUID, project: String) -> [LockEntry]
func holds(project: String) -> [LandingHold]                                      // LandingService reconciles them at launch
// LockStore's file gains an optional "landings": [LandingHold]; `v` stays 1
```
- **The path decides the scope, not the holder.** A path belongs to the lane whose root contains it, the longest match first. One request may span two lanes. A lane agent that edits the main checkout takes a main-lane lock.
- Every git reading is grouped by root: `settle`, `freedByACommit`, `sweepCommits`, and the check before a denial. The applied-reading stamps are keyed by project, lane and path.
- `check` from a lane's checkout is judged in that lane. From `_landing`, or any other checkout, it stays `ok`.
- `saveLive` writes every lane root, so the guard refuses in a lane too while the app is down.
- A denial by a hold answers `held` with `LockText.landing`. It does not mark the agent Contested, because no agent is in its way.

- [ ] **Step 1: Write failing tests.**
  - `testTwoLanesHoldOnePathAtOnce`, `testTwoAgentsInOneLaneDoNot`.
  - `testACleanMainDoesNotFreeALanesLock`: main's git says clean, the lane's says dirty.
  - `testACommitInALaneFreesItsLock`.
  - `testALaneAgentInTheMainCheckoutLocksThere`, `testOnePatchAcrossTwoCheckouts`.
  - `testTheGuardJudgesACommitInItsOwnLane`, `testACommitInTheLandingWorktreeIsAllowed`.
  - `testTheFirstEditAfterARestoreIsLocked`: the lane root was prepared.
  - `testAHoldSurvivesARestart`, `testALockFileFromPhaseTwoStillLoads`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LockServiceTests,LockStoreTests,LockLaneTests,LockHookEntryTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Replace only the two tests that pin today's rule for other worktrees: `testAFileOutsideTheCheckoutIsNeverLocked` keeps its meaning for a path in no lane, and `testACommitInAnotherWorktreeIsAllowed` for a worktree that is no lane.
- [ ] **Step 4: Run again,** plus `CheckoutGitTests,LockWiringTests,LockEndToEndTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): each lane has its own file locks"`.

### Task 10: Tabs in a lane (group 2, depends on 1)

**Files:**
- Modify: `SessionStore.swift` (`createSession` :4523, `launchEnvironment` :3853, the missing-folder fallback :5753 and :7400, trust :13057), `SessionModel.swift`, `SessionPersistence.swift`, `Swarm/SwarmSpawner.swift`, `Usage/HandoffHost.swift`, `Agents/ClaudeFolderTrust.swift`; `Sources/IntakeKit/FlightControl/ContractValues.swift` (`TaskRef`), `Swarm/TaskPrompt.swift`, `HandoffPrompt.swift`
- Test: `ControlLaunchEnvironmentTests.swift`, `SessionPersistenceTests.swift`, `StoreSwarmSpawnerTests.swift`, `TaskPromptTests.swift`, `HandoffPromptTests.swift`, `HandoffHostTests.swift`, `ClaudeFolderTrustTests.swift`

**Interfaces:**
```swift
public struct LaneRef: Codable, Equatable, Hashable, Sendable { public var branch: String; public var worktree: String; public var index: Int }   // IntakeKit; index from 1
var lane: LaneRef?                                        // Session; persisted, optional
// TaskRef gains: public var lane: LaneRef? = nil; public var checkout: URL { lane's worktree, else project }
func createSession(…, swarmAgent: Bool = false, lane: LaneRef? = nil)     // the working directory is lane.worktree
public static func text(for task: TaskDetail, lane: LaneRef? = nil, stack: String? = nil) -> String      // TaskPrompt
```
- **Environment of a lane tab:** `BEADS_DB=<main checkout>/.beads/beads.db` (absolute, and only when that file exists) and `FLIGHT_DECK_LANE_INDEX`.
- **Prompt line, exact:** `"You are working on the branch <branch> in <worktree>. Commit there; never switch branches, and never edit files in another checkout of this project."` With a shared stack: `"Before you use the <name> stack, run `flightdeck lock add stack:<name>`, and release it when you are done."`
- **A lane whose worktree is gone** never falls back to main. Its tab does not start, and shows "its worktree is gone".
- **Trust.** A lane's folder counts as trusted when an account trusts the project's own folder. Flight Deck made the worktree from that repository. No other folder gains trust.
- `HandoffPrompt` names the checkout next to "run `git status`". The replacement agent opens in the same lane.

- [ ] **Step 1: Write failing tests.**
  - `testALaneTabUsesTheMainTaskStore`, and that it survives a save and restore; a main tab has neither variable.
  - `testALaneAgentOpensInItsWorktreeFiledUnderTheProject`.
  - `testALaneTabNeverFallsBackToMain`.
  - `TaskPromptTests.testTheLaneAndTheStackAreNamed`, and that the result stays under `budget`.
  - `HandoffHostTests.testTheReplacementOpensInTheSameLane`.
  - `ClaudeFolderTrustTests.testALaneOfATrustedProjectIsTrusted`, `testASiblingFolderIsNot`.
- [ ] **Step 2: Run** those classes in their lanes. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `CreateSessionOverridesTests,TabWorktreeTests,HandoffDriverTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): agent tabs that work in a lane"`.

### Task 11: A prerequisite's code has arrived (group 2, depends on 4)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Lanes/LaneVisibility.swift`
- Modify: `Sources/IntakeKit/FlightControl/Swarm/ReconcilePlanner.swift`
- Test: `LaneVisibilityTests.swift` (new, real git), `ReconcilePlannerTests.swift`

**Interfaces:**
```swift
@MainActor final class LaneVisibility {           // <swarms root>/closes/<hash>.json: {"v":1,"closes":{task:{commit,lane,at}}}
    init(root: URL, git: LandingGit, now: @escaping () -> Date = Date.init)
    /// Records the tip of `checkout` as the task's closing commit.
    func noteClose(_ task: String, project: String, lane: String, checkout: String) async
    func noteReopened(_ task: String, project: String)
    /// Open task → the closed prerequisite whose code is not in this checkout yet.
    func hidden(project: String, checkout: String, graph: GraphSnapshot) async -> [String: String] }
// ReconcilePlanner.plan(…, hidden: [UUID: [String: String]] = [:])       // by swarm id
// TaskWhy: case waitingForCode(id: String, title: String)                // line: "waiting for <title> to reach this branch"; never Unstaffed
```
- A prerequisite with no record holds nothing: it closed before the lanes did, or outside them. A commit once seen in a checkout is remembered, so each is asked about once.
- `noteClose` is called where a swarm confirms a close. For a task closed outside any swarm, the reconciler's pass records the main checkout's tip.
- A project that never had a branch lane makes no git call and writes no file.

- [ ] **Step 1: Write failing tests.** `testATaskWaitsForCodeFromAnotherLane` (both directions, and it clears after the merge); `testAClosedTaskWithNoRecordHoldsNothing`; `testACommitThatNoLongerExistsHoldsNothing`; `testAGitThatCannotAnswerHoldsTheTask`; `testReopeningForgetsTheCommit`; `testAProjectWithoutLanesAsksGitNothing`. `ReconcilePlannerTests.testAHiddenPrerequisiteIsAReasonNotUnstaffed`, and that it neither launches nor wakes a swarm by itself.
- [ ] **Step 2: Run** `FD_TEST_FILTER=ReconcilePlannerTests ./scripts/test-logic.sh` and `FD_TEST_FILTER=LaneVisibilityTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): a task waits until its prerequisite's code is in its checkout"`.

### Task 12: `flightdeck landing` (group 2, depends on 8)

**Files:**
- Create: `Sources/FlightDeckCLI/LandingCommand.swift`
- Modify: `CLIArguments.swift`, `CLIRunner.swift`, `CLIHelp.swift`, `RawHelp.swift`
- Test: `Tests/FlightDeckTests/LandingCLITests.swift` (new)

```
flightdeck landing status [P] [--json]          flightdeck landing log <intake>
flightdeck landing retry <intake>
The Integrator's: landing resolved · landing blame <task>… --reason TEXT
                  landing file --title TEXT [--body TEXT] · landing not-ours --reason TEXT
exit: 0 ok · 1 refused · 2 usage · 69 not running
```
- `<intake>` resolves with `CLIIntakeResolver`. Bodies accept `--file`, as `peer send` does. The last four are on their own help page.

- [ ] **Step 1: Write failing tests:** parse each form; the exact text for a landing in each stage; the exit codes; `status` asks the app and never prints an older snapshot.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LandingCLITests,CLIArgumentsTests,TerminologyGuardTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): flightdeck landing"`.

### Task 13: Swarms take lanes (group 3, depends on 2, 3, 9, 10 and 11)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Lanes/LaneKeeper.swift`
- Modify: `Sources/IntakeKit/FlightControl/Swarm/SwarmRecord.swift`; `Swarm/SwarmService.swift` (`launch` :216), `SwarmController.swift` (:94, :129, :250, :334, :498, :535), `SwarmReconciler.swift`, `SwarmAnnotations.swift:152`, `SessionStore.swift` (:3176, :3222, `useSwarmService`)
- Test: `LaneKeeperTests.swift`, `SwarmLaneTests.swift` (new), `SwarmRecordTests.swift`, `SwarmServiceTests.swift`, `SwarmReconcilerTests.swift`, `SwarmTestSupport.swift`

**Interfaces:**
```swift
// SwarmRecord
public struct SwarmHold: Codable, Equatable, Sendable { public enum Kind: String, Codable, Sendable { case preparing, landing }
    public var kind: Kind; public var reason: String }
public var hold: SwarmHold?                        // claims nothing, does not finish or park, and is never Unstaffed
public var laneIndex: Int?
public var laneNote: String?                       // why it shares main, e.g. "separate branches are not set up for this project"
@MainActor final class LaneKeeper {
    enum Choice: Equatable { case main(note: String?), branch(name: String, worktree: String, index: Int) }
    init(worktrees: LaneWorktree, settings: @escaping (String) -> LaneReadiness, runSetup: @escaping (String, LaneRef) async -> Bool)
    func choose(project: String, intake: UUID?, title: String, live: [SwarmRecord], previous: SwarmRecord?) -> Choice   // synchronous
    func prepare(_ record: SwarmRecord) async -> Result<Void, LaneWorktree.Failure>
    func retire(_ record: SwarmRecord, main: String) async -> LaneWorktree.Removal }
// SwarmService
func setHold(_ hold: SwarmHold?, swarm: UUID); func lanes(project: String) -> [LaneRoot]
// SwarmController.Dependencies
var hidden: (String) -> String?                    // task → the prerequisite it waits for
var hasUnlandedWork: (UUID) async -> Bool
var closed: (String, SwarmRecord) async -> Void    // LaneVisibility.noteClose
```
- **`choose`,** first match wins:
  1. `previous` on a branch whose worktree still exists: the same lane.
  2. No other live swarm: main.
  3. No intake (Run Ready Tasks): main, as today.
  4. Settings `ready`: a branch with the lowest free index.
  5. Otherwise main, with a note.
- `launch` stays synchronous. A branch swarm starts with hold `preparing`. `prepare` makes the worktree and runs the setup command in it. Success clears the hold. Failure pauses the swarm with the banner `"Its worktree could not be made: <why>"`, and Resume tries again.
- **Finishing.** When every task is closed but `hasUnlandedWork`, the controller sets hold `landing` ("landing its last wave") and does not stop. After a finished stop, `retire` runs.
- **Stopped by hand, or turned off:** the branch and worktree stay. The log and the card name them.
- `dirtyPaths` and every text that says "the shared checkout" use the swarm's own checkout. The hand-off snapshot's `TaskRef` (`SwarmService.swift:418`) carries the lane.

- [ ] **Step 1: Write failing tests.**
  - `LaneKeeperTests`: one test per `choose` rule; `testTwoLanesNeverShareAnIndex`.
  - `SwarmLaneTests.testTheSecondIntakeGetsABranchAndTheFirstIsUntouched`, `testAProjectThatIsNotSetUpSharesMainAndSaysSo`.
  - `testNothingIsClaimedWhileAWorktreeIsMade`, `testAFailedWorktreePausesWithItsReason`, `testResumeTriesTheWorktreeAgain`.
  - `testARelaunchKeepsItsBranch`, `testALaneTaskWaitsForCode`: no claim, and `swarm why` gives the reason.
  - `testASwarmWithUnlandedWorkDoesNotFinish`, `testAStoppedLaneIsKept`.
  - `SwarmReconcilerTests.testAHoldIsNotUnstaffed`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LaneKeeperTests,SwarmLaneTests,SwarmServiceTests,SwarmReconcilerTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus every class in `rg -l 'class Swarm.*Tests' Tests/FlightDeckTests`, and `FD_TEST_FILTER=SwarmRecordTests ./scripts/test-logic.sh`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): a second intake works on its own branch"`.

### Task 14: The Integrator (group 3, depends on 5, 8 and 10)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Landing/LandingAgent.swift`, `Sources/IntakeKit/FlightControl/Landing/LandingPrompt.swift`
- Test: `LandingAgentTests.swift`, `Tests/IntakeKitTests/FlightControlL3/Landing/LandingPromptTests.swift`

**Interfaces:**
```swift
@MainActor final class LandingAgent: LandingHelper {     // <swarms root>/landings/agents.json: project → {session, name, askedAt, nudged}
    struct Inputs { var open: (String, LaunchOverrides, String) async -> UUID?     // project, agent and model, worktree
        var deliver: (UUID, String) async -> Bool; var activity: (UUID) -> SessionActivity?; var close: (UUID) -> Void
        var route: (String) -> LaunchOverrides }
    init(root: URL, inputs: Inputs, now: @escaping () -> Date = Date.init)
    func isIntegrator(_ session: UUID, project: String) -> Bool
    func pass() -> [UUID]                                // runs whose Integrator has stopped answering
    }
public enum LandingPrompt { public static func conflict(_ run: LandingRun, tasks: [TaskDetail], plans: [String]) -> String
    public static func failure(_ run: LandingRun, logs: [String], mainLog: String?, failures: [String], tasks: [TaskDetail], undecided: Bool) -> String }
```
- One tab per project, opened in `_landing` with `swarmAgent: false`, reused for later questions, and opened again if the user closed it. Routed as kind `integrate`; with no matching rule, Claude. The kind is not seeded, so planning never offers it.
- **The conflict prompt says:** keep both sides' intent; resolve only the named files; commit nothing else; then run `flightdeck landing resolved`. If the two intents cannot both hold, say so in one line that starts `BLOCKED:`. That halts the landing and asks the user.
- **The failure prompt says:** read the logs, change no code, then run exactly one of `landing blame`, `landing file` or `landing not-ours`.
- `retire` closes the tab only when it is idle. Its conversation can be reopened.

- [ ] **Step 1: Write failing tests.** `testOneTabPerProjectIsReused`, `testAClosedTabIsOpenedAgain`, `testItIsFoundAgainAfterARestart`, `testASilentIntegratorIsNudgedOnceThenReported`, `testItClosesWithTheLastLaneAndNotWhileBusy`, `testABlockedIntegratorHaltsTheLanding`. `LandingPromptTests`: under 7,500 characters with ten tasks and long logs; names every command above; passes the no-bypass word list.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LandingPromptTests ./scripts/test-logic.sh` and `FD_TEST_FILTER=LandingAgentTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): an Integrator resolves conflicts and reads failed tests"`.

### Task 15: The landing service (group 4, depends on 4–7, 13 and 14)

**Files:**
- Create: `Sources/FlightDeck/FlightControl/Landing/LandingService.swift`, `LandingStore.swift`
- Modify: `FlightControlComposition.swift`, `Swarm/SwarmBackend.swift`, `Fleet/FleetService.swift` (the Task 8 stub)
- Test: `LandingServiceTests.swift` (real git, fake backend, agent and gate), `LandingStoreTests.swift`, `BrSwarmBackendTests.swift`

**Interfaces:**
```swift
@MainActor final class LandingService {
    struct Inputs { var lanes: (String) -> [SwarmRecord]; var waves: (SwarmRecord) -> (closed: Set<Int>, canWork: Bool)?
        var settings: (String) -> LaneReadiness; var mainIntake: (String) -> UUID?
        var message: (UUID, String) async -> Bool; var alert: (LandingRun, String) -> Void }
    init(inputs: Inputs, git: LandingGit, gates: GateRunner, locks: LockService, checkout: CheckoutGit, backend: SwarmBackend,
         store: LandingStore, now: @escaping () -> Date = Date.init)
    weak var helper: LandingHelper?
    func pass() async                                     // from the reconciler's clock; one at a time
    func handle(_ request: WireLandingRequest, caller: ControlCaller) async -> WireLandingReply
    func view(_ swarm: UUID) -> WireLanding?
    func hasUnlandedWork(_ swarm: UUID) async -> Bool }
// LandingStore: <swarms root>/landings/<hash>.json: {"v":1, main branch, runs, landed waves by intake, main's gate results by commit}
// SwarmBackend
func reopen(_ id: String, comment: String, project: URL) async -> Bool
func createTask(title: String, description: String, block: ExecutionBlock, intake: UUID, project: URL) async -> String?   // stamped fd:<intake>:landing-<n>
```
**One pass, per project:**
1. For each branch lane, if `LandingPolicy.due`, start a run: hold the swarm ("landing wave 2") and wait until no agent of it has a task.
2. The oldest queued run takes the turn. Make `_landing` if it is not there, with the same copies and setup command. Build M. On a conflict, ask the helper.
3. Test M. In `shared` mode, the gate first takes the token `stack:<name>`. Judge it, then repeat or test main as the verdict says. Main's result is kept per commit.
4. **Passed:** hold the paths M changes. Read those paths with `CheckoutGit.dirty`, not only the lock table: it sees shell edits too, and **nil means not clean**. When all are clean, `land`, then end the hold.
5. **Landed:** update the lane, clear the swarm's hold and record the wave. Then, for every other lane with a task in `hidden`, run `git.update`.
6. **`ours`:** ask the helper. `blame` reopens the tasks with the last 60 log lines and the log's path. `file` creates a task in the lane's intake with the execution block of the newest closed task. The hold clears, so the lane can do the fix. When those tasks close, the run starts again.
7. **`mainIsRed`:** land. File one task per main commit range in the main-lane intake. With no such intake, create a need and alert.

- **After a restart,** each run continues from what git and the gate files say, not from its saved stage alone. If M is already on main, it has landed.
- A lane whose settings are no longer `ready` keeps its work and halts with the reason.

- [ ] **Step 1: Write failing tests.**
  - `testAWaveLandsOnMainAndTheLaneGoesOn`, `testTheLaneFinishesRunningTasksFirst`, `testTheLastWaveLandsBeforeTheSwarmFinishes`.
  - `testALandingWaitsForAnAgentInItsFiles`: no landing while dirty, one message at 5 minutes, landed after the commit. `testAFileNoAgentHoldsAsksTheUserAtOnce`.
  - `testARestartAtEveryStageEndsWithOneLanding`: for each stage, rebuild the service from disk. Main has M once.
  - `testMainMovingElsewhereIsNotTestedAgain`, `testMainChangingOurFilesIsTestedAgainAndHaltsAtThree`.
  - `testAFlakyFailureLands`, `testARedMainIsFiledWithTheMainIntakeAndTheLaneLands`, `testARedMainWithNoIntakeAsksTheUser`.
  - `testABlamedTaskIsReopenedWithTheOutput`, then closing it lands the wave.
  - `testTwoLanesLandOneAfterTheOther`, `testALaneWaitingForCodeIsUpdated`.
  - `testAChangedGateCommandIsNotRunUntilApproved`.
  - `testOnlyTheProjectsIntegratorMayAnswer`.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LandingServiceTests,LandingStoreTests,BrSwarmBackendTests ./scripts/test-unit.sh`. Expected: FAIL.
- [ ] **Step 3: Implement. Step 4: Run again,** plus `FleetServiceTests,SwarmReconcilerTests`. Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(fc): each wave lands on main through the project's tests"`.

### Task 16: Mac screens (group 5, depends on 13, 14 and 15)

**Files:**
- Modify: `Sources/IntakeKit/IntakeDisplayStatus.swift`, `Sources/FlightDeck/Intake/IntakeWire.swift:83`, `IntakeStatePill.swift`, `IntakeRail.swift`, `IntakeSwarmSlot.swift`, `FlightControlSidebarStatus.swift`, `Swarm/SwarmAnnotations.swift`, `Swarm/SwarmWire.swift`, `FlightControlSettingsTab.swift`
- Create: `Sources/FlightDeck/FlightControl/Lanes/LaneSettingsSection.swift`
- Test: `IntakeDisplayStatusTests.swift`, `SwarmWireEmissionTests.swift`, `LaneSettingsSectionTests.swift` (new), `TerminologyGuardTests.swift`

- **Landing** is a new `Execution`, placed after Unstaffed, and before Completed while a landing is open. Neutral color. It asks for you only when `needsYou`.
- **The intake card** gets one line under the swarm's: "On branch fc/history-1a2b3c4d" or "Shares main: separate branches are not set up", with **Set Up…**. While landing it adds one more, such as "Landing wave 2 · running tests · 12 min", "Landing waits for CopperDuck to commit Router.swift" or "Landing stopped: …", with **Show Log** and **Retry**.
- **The sidebar chip** for the Integrator reads "Integrator". Lane agents keep their task chip: a branch name does not fit.
- **Settings → Flight Control → Parallel intakes,** for the chosen project: files to copy (the proposal, with sizes), setup command, test command, failure pattern with a **Try on the last log** button, and the stack mode. **Approve These Commands** shows the exact text. A changed command reads "Changed since you approved it".
- The release sheet says when a release will start on its own branch.

- [ ] **Step 1: Write failing tests:** the order of the states with a landing; attention only when it needs you; every line above, word for word; the section's states (not set up, needs approval, ready, invalid file).
- [ ] **Step 2: Run** them. Expected: FAIL. **Step 3: Implement. Step 4: Run again,** plus `IntakeRailTests,FlightControlSettingsTabTests`. Expected: PASS.
- [ ] **Step 5: Look at it.** Render the card in each landing stage and the settings section, light and dark, with the snapshot harness. Check them against the app's other cards before committing.
- [ ] **Step 6: Commit** the files above: `git commit -m "feat(fc): an intake shows its branch and its landing"`.

### Task 17: Phone screens (group 5, depends on 8)

**Files:** Modify `Sources/FlightDeckMobile/IntakeStyle.swift`, `IntakeGlyph.swift`, `SwarmStyle.swift`, `ReleasedNowModel.swift`, `FleetModel.swift` (claims `landingState`). Test: their existing classes in `Tests/FlightDeckMobileTests/`.

- The row reads "Landing", with the Mac's line under it. Red only when it needs you. `BannerPolicy` must say why the landing stopped, not "its swarm paused".

- [ ] **Step 1: Write failing tests** for the word, the glyph, the line and the banner, and for a Mac that sends no `landing`.
- [ ] **Step 2: Run** `scripts/test-ios.sh` with `FD_IOS_ONLY` set to those classes. Expected: FAIL. **Step 3: Implement. Step 4: Run again.** Expected: PASS.
- [ ] **Step 5: Commit** the files above: `git commit -m "feat(phone): an intake that is landing says so"`.

### Task 18: Docs (group 5, depends on nothing)

**Files:** Modify the spec, `docs/ARCHITECTURE.md`, `docs/FOLLOWUPS.md`, `docs/AGENT-OPERATIONS.md`

- [ ] **Step 1: The spec.** Add "Amended 2026-12-15 (Phase 3)" under §2 and §3 with the changes at the top of this plan, and correct what they contradict.
- [ ] **Step 2: ARCHITECTURE.** Add "Lanes and landing": how a lane is chosen, the task store, lock scopes and holds, a landing's stages, the gate, and what survives a restart.
- [ ] **Step 3: FOLLOWUPS.** Correct the two phase 2 entries that were wrong: the second `swarm pause` was never needed (`swarm ls` printed an older snapshot), and the "regex" failure was another app's window. Record the hook timing: 50 runs on the installed app, p50 26 ms, p95 79 ms, max 116 ms, for a caller that takes no lock. Add what this phase leaves out.
- [ ] **Step 4: AGENT-OPERATIONS.** What `<repo>.fc/` is, and that nobody works in `_landing` by hand.
- [ ] **Step 5: Commit** the four files: `git commit -m "docs(fc): lanes and landing, phase 3"`.

### Task 19: Proof and full gates (group 6, depends on all)

**Files:** Create `Tests/FlightDeckTests/FlightControlL3/Integration/LaneEndToEndTests.swift`

- [ ] **Step 1: The spec's proofs,** in a temporary repository with real git, real hooks, the built CLI and stub agents:
  - `testTwoIntakesRunAndTheSecondLandsOverUncommittedWork`: the main agents' edits survive byte for byte, and no lane commit contains `.beads`.
  - `testALandingInAHeldFileWaitsForTheCommit`.
  - `testAConflictIsResolvedByTheIntegratorAndLands`.
  - `testARedGateReopensTheRightTask`.
  - `testALaneTaskWaitsForMainsCode`.
  - `testMainAlreadyRedBlamesNoLane`.
  - `testTheAppRestartsDuringTheTests`: the gate is adopted, and there is one landing.
- [ ] **Step 2: Run** `FD_TEST_FILTER=LaneEndToEndTests ./scripts/test-unit.sh`. Expected: PASS. If one fails, fix the owning task's code, not the test.
- [ ] **Step 3: Full gates.** `./scripts/test-logic.sh`; `./scripts/test-unit.sh`; `scripts/test-ios.sh`; `./scripts/test-ui-flight-control.sh` once; a Release build. The leak hook passes on `git diff master` and on `git log master..HEAD --format=%B`.
- [ ] **Step 4: Measure** with a 50-task project and three lanes: the landing pass's main-thread time (at most **16 ms** a pass with nothing to land), and git processes per minute when idle (at most **12**). Report the numbers.
- [ ] **Step 5: A live trial before it is offered for install.** In a new scratch project, with the maintainer's go-ahead because it opens real agents: two small intakes, one forced conflict, one forced red test. Report what happened.
- [ ] **Step 6: Commit** the test file: `git commit -m "test(fc): two intakes, two checkouts, one main, end to end"`.
- [ ] **Step 7: After it is installed.** Nothing changes in a project until its setup is approved. Propose settings for A–E and show them; approve none.
