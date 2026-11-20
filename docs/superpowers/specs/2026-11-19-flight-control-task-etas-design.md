# Flight Control task ETAs and re-estimation — design

Date: 2026-11-19 · Status: approved

## 1. Why

Flight Control turns a plan into tasks and a swarm runs them. Nothing tells you how long that
will take, either before you release or while the swarm runs. The maintainer wants:

- an ETA on each task;
- a whole-project ETA. The maintainer proposed "the sum of the longest task in each wave", unless
  a more accurate calculation exists;
- after each wave completes, an agent re-estimates every task that has not finished yet, so the
  ETA improves as real durations come in.

## 2. What the code does today (facts the design rests on)

- **Waves are a planning concept only.** `TaskSet.wave` is the longest `blocks` path to a task
  (`Sources/IntakeKit/Tasks/TaskSet.swift:48`, `:394`). The swarm never reads it.
- **The swarm uses a continuous ready queue with a cap.** `SwarmController.fillSlots()`
  (`SwarmController.swift:136-178`) runs every 5 s, and also at once when a task closes
  (`taskSetChanged`, `:79-105`). It fills `cap − active − pending` slots from `br ready` in
  `br scheduler` order. A wave-3 task starts as soon as its own blockers close, even if other
  wave-2 tasks are still running.
- **Caps:** overall `SwarmRecord.cap` (default 3, range 1–16, `LaunchSheet.swift:59,279`),
  per-pool caps (`poolCaps`), and account headroom (`LeasePolicy`). Hand-offs at the 0.95
  threshold restart a task on another account.
- **Pause:** a swarm pause stops new claims, but running agents keep working
  (`SwarmController.swift:180`). A swarm restored from disk comes back paused.
- **`br` has a native estimate field:** `estimated_minutes`, set with `br create -e` and
  `br update --estimate`. It appears in `list`, `ready` and `scheduler` JSON, and it does not
  affect ranking. Flight Deck never writes or reads it.
- **Per-task actual durations already exist:** each `swarm-log/<swarm>.jsonl` entry
  (`SwarmLogEntry`, `SwarmRecord.swift:192-205`) has `at`, `kind` (`claim`, `close`, `reopen`,
  `handoff`, `pause`, `resume`, …), `task` and `session`. Claim-to-close time can be rebuilt from
  it. No product code reads it.
- **Tasks are written by the planning rounds.** Encode creates them (`RoundPrompts.encode`).
  Polish, fresh eyes, dedup and revise patch them. The op schema is strict: every field is
  required (`Triage.op`, `Triage.swift:29-47`). `BeadWriter` writes them to `br`
  (`BeadWriter.swift:73-124`).
- **Phone:** the review wave map (`ReviewWaveMap*.swift`) shows waves and status only in review.
  After release the phone gets a count and a result (`IntakeService+PhoneReview.swift:80-89`).
  `WireSwarm`/`WireSwarmAgent` (`FleetKit/SwarmWireTypes.swift`) carry no timestamps.

## 3. Goals

1. Every task the plan creates has an estimate in minutes, from the planning rounds. It is shown
   in review and written to `br` on release.
2. A project ETA appears in review, in the launch sheet (for the cap you are choosing), and while
   the swarm runs. It is a duration ("about 2 h 40 m left") and, while running, a clock time
   ("done around 4:40 PM").
3. While running, each task shows its state against its estimate: estimate, elapsed, overrun,
   and the actual time once it is done.
4. When a planned wave completes, an estimator agent re-estimates every task that is not done.
   It uses the actual times so far. The new estimates go to `br`, and the ETA updates.
5. Mac and phone (the maintainer's decision). The phone gets the project ETA, the current wave,
   and per-task ETAs, in review and after release.

## 4. Non-goals

- Changing dispatch order. A critical-path-first scheduler would finish sooner, but it is a
  separate change (follow-up, §12).
- Cost or token estimates.
- Deadlines, or warnings tied to a target date.
- ETAs for a `.allReady` swarm (not tied to an intake). Its tasks show any estimates they have
  in `br`, but it gets no project ETA and no re-estimation *(my call: waves are defined only for
  an intake's task set)*.
- Re-estimating during planning. Before release, the estimates belong to the planning rounds.

## 5. Anti-goals: a failure even if it technically works

- **Fake precision.** Show "~25m", never "23m". Round to 5 min under an hour and 15 min above.
  Always use the "~" prefix.
- **An ETA that jumps on every tick.** The projected total changes only on a close, a claim, a
  re-estimate, or a pause or resume. Before launch, moving the launch sheet's cap stepper also
  changes it. A running swarm's cap is fixed. Between those events, the clock-time ETA holds
  still and the remaining time counts down.
- **Re-estimation that slows the swarm.** It runs off to the side. Claims and ticks never wait
  for it.
- **A silent bad re-estimate.** The validator rejects out-of-range or unknown-task estimates,
  and every change is logged with its reason, so you can see why the ETA moved.
- **The word "bead" anywhere in the UI** (the `UIText` guard test).

## 6. Approaches to the project ETA

The maintainer's formula, *Σ over waves of the longest task in the wave*, assumes two things.
First, that each wave starts only when the previous wave ends. Second, that every task in a wave
runs at the same time. The swarm meets neither assumption:

- **It overestimates when the cap is high.** A wave-3 task waits only for its own blockers. A
  long wave-2 task that blocks nothing in wave 3 does not hold up wave 3.
- **It underestimates when a wave is wider than the cap.** With cap 3 and a 10-task wave, that
  wave takes about four rounds of its longest tasks, not one.

Three ways to compute it:

| Approach | Accuracy | Cost |
|---|---|---|
| A. Wave sum (as proposed) | Wrong in both directions above. Exact only when the cap ≥ the widest wave *and* every wave's longest task blocks the next wave. | Trivial. |
| B. Critical path (longest estimate-weighted `blocks` chain) | A true lower bound. Ignores the cap, so it is too optimistic when waves are wide. | Trivial. |
| **C. Simulate the swarm** (list scheduling) | Matches how the swarm actually dispatches: the ready queue in scheduler order, filled up to the cap. It handles both of A's failures. | Small. 150 tasks is microseconds of work. |

**Pick C**, as the maintainer allowed ("unless there's a more accurate calculation"). The ETA
popover also shows B as "fastest possible with unlimited agents". That tells you whether raising
the cap would help.

**Which tasks count** *(my call)*:

- **Swarm tasks** are the tasks the swarm runs: the ones the release created (`idMap.values`,
  the swarm's `.intake` filter). Only these take slots, and only these define waves and wave
  completion (§8.1).
- **Outside blockers** are `.edit`, `.reopen` and `.existing` nodes that a swarm task depends
  on. The swarm never claims them. Someone else runs them, so they use no slot.
  - An outside blocker that is done counts as done.
  - An open one with a `br` estimate counts as finishing at `now + remaining`.
  - An open one with no estimate counts as finishing now. The ETA is then labelled
    "waiting on N outside tasks". It is a floor, not a forecast.
- Outside tasks that no swarm task depends on are left out.

**Simulation, precisely** (`ProjectETA.simulate`, pure, in IntakeKit):

- **Input:** the swarm tasks and outside blockers, with their `blocks` edges, each task's
  remaining minutes, the cap, the scheduler order (§7.4), and a per-task overhead.
- **Remaining minutes per task:**
  - done: 0;
  - in progress: `max(estimate − elapsed, 10% of estimate, 1 min)`. An overrunning task still
    counts as some work left;
  - not started: estimate + overhead.
- **Overhead:** the median claim-to-prompt time from the swarm logs, or 1 min with no history.
- **Event loop:**
  1. At t = 0, the in-progress tasks hold slots.
  2. Fill the free slots from the ready queue, in scheduler order.
  3. Advance to the next finish and release the tasks it unblocks.
  4. Repeat until every task is done.
- **Output:** makespan in minutes, plus a per-task projected start and finish. The projected
  finish of a task is its own ETA ("starts ~3:10, done ~3:35").
- **Effective cap:** `min(cap, sum of the per-pool caps that can run the tasks)`. Account
  headroom and hand-offs are not modelled. They show up as overrun, and the next re-estimate
  absorbs them *(my call)*.
- **Missing estimates:** a task with no estimate (an older plan, or an `editTask` on a task that
  never had one) uses the median estimate of its task kind in this set. If its kind has none,
  it uses the median of the whole set. It is shown as "~?" with a tooltip. If no task has an
  estimate, no ETA is shown.

## 7. Estimates

### 7.1 Unit and meaning

- **Unit:** integer **minutes**: wall-clock time for one agent from claim to close.
  - A swarm pause does not stop a task's clock, because running agents keep working.
  - Time the app was not running also counts *(my call: the agents' sessions keep running)*.
- **Range:** 1–1440. The validator rejects values outside it.

### 7.2 Where the first estimates come from

- **Op schema:** add `estimateMinutes` (integer or null) to `Triage.op`. Strict mode puts it on
  every op. Only `createTask` and `followUp` set it.
- **Model:** add `estimateMinutes: Int?` to `NewBead` and to the `followUp` op. `editTask`'s
  `set` (`FieldSet`) also gets `estimateMinutes`, so a later intake can re-size an existing task.
- **Rules:** `Triage.changeSetRulesText` adds a short rule: estimate each new task as the minutes
  one coding agent needs from start to close, including tests and verification.
- **Calibration:** the encode prompt (and the polish, fresh-eyes, dedup and revise prompts) get
  a **calibration block** when this project has history (§7.3): the median actual/estimate ratio
  and the median actual minutes per task kind.
- **Patching rounds** may change an estimate in the same way they change any other field.
- **Release:** `BeadWriter` passes `-e <minutes>` on create, and `--estimate` on an `editTask`
  that sets it.
- **Review:** the inspector's estimate field can be edited, as any other field can (it goes in
  `reviewPatch`).

### 7.3 Actuals and history

- **`TaskActuals`** (pure, IntakeKit) rebuilds each task's actual minutes from the swarm log:
  - It measures from `claim` to `close`, in wall-clock time.
  - A `reopen` starts a new attempt. The actual is the sum over attempts.
  - A `handoff` counts, because the restart is real cost.
  - It reads every swarm log that ran the intake's tasks, so a stop and relaunch does not lose
    actuals.
  - A task closed outside the swarm (by a person or another session) has no claim, so it gets
    no actual. It is left out of calibration.
- **`estimate-history.jsonl`** is kept **per intake**, in the intake's directory next to
  `intake.json` *(my call: the `plan` and `review` lines exist before any swarm, and a
  relaunch gets a new swarm id)*.
  - One line per change: the task, the old and new minutes, the source (`plan`, `review`,
    `intake:<id>` for a later intake's `editTask`, or `reestimate:<wave>`), the reason, and the
    time.
  - The Inspector reads it. It is also the record for measuring estimate accuracy later.
- **Project calibration** comes from closed tasks that have an actual and an estimate, across
  this project's intakes.
  - Each actual is compared with **the estimate the task had when it was claimed** *(my call)*.
    A re-estimate made while the task was running is anchored on its elapsed time, so using it
    would push the ratio toward 1.0.
  - It gives the median actual/estimate ratio, and the median actual per task kind.
  - Calibration needs at least 5 such tasks; otherwise there is none.

### 7.4 Scheduler order in the simulation

- `br scheduler` ranks only the tasks that are ready now. The simulation puts those first, in
  the order of the last `br scheduler --format json` the swarm read.
- Tasks that are not ready yet, and every task before launch, use `br`'s fallback order:
  priority, then `created_at`, then id. Before release, plan order stands in for `created_at`.
- `br` ignores `estimated_minutes` when it ranks, so writing estimates does not change dispatch.

## 8. Re-estimation after each wave

### 8.1 When

- **Waves** are the planned waves of the intake's live `TaskSet`, over its swarm tasks (§6).
- **Wave n is complete** when every swarm task in it is done or deferred.
- **Detection:** the check runs against the live task set each time it changes, not on the
  agent-close path. The agent-close path does not see a deferral, or a close by a person or
  another session.
  - The hook goes in `SwarmService.applyProjections` (`SwarmService.swift:154`), which already
    runs on every `.beads` change. `SwarmController` holds no intake data, by design
    (`SwarmRecord.swift:12-13`), so the hook does not go there.
  - `SwarmService` builds the intake's live `TaskSet` (the same build `ReleasedTaskWatcher`
    does) and calls `WaveProgress` on it.
  - Because the queue is continuous, waves can finish out of order: wave 3 can complete before
    a slow wave-2 task does. Each wave fires once, at its own completion *(my call)*.
- **State:** `Intake` gains `reestimatedWaves: Set<Int>` *(per intake, so a stop and relaunch
  does not fire a wave twice)*.
- **Skips:**
  - None when no swarm task is left unfinished. This replaces a "skip the last wave" rule,
    because the highest wave can finish while lower-wave tasks are still open.
  - None while no swarm is running or paused for the intake.
  - If one is already running when the next wave completes, the newer request replaces the
    queued one. At most one runs and one waits.

### 8.2 Who

- **The estimator** is a new headless seat. It is not a swarm worker. It is run by Flight Deck
  through the same headless path the planning rounds use (`Headless`, `RoundExecutor`).
- **It can read:** the repo, and `br show`/`br list`. It cannot write to `br` (as for planning
  seats, `Headless.swift:63`).
- **Provider and model:** the intake's encoder seat config *(my call: that seat wrote the
  original estimates, and it is already configured per intake)*.
- **Account:** it takes a lease from the `CapacityLedger` like any planning seat. When no lease
  is available, it waits for the next tick. It does not use a swarm slot.

### 8.3 Input (the `reestimate` prompt, in `RoundPrompts`)

- The intake's final plan.
- Every task in the set: id, title, description, acceptance, kind, wave, status, the original
  estimate, the current estimate and the estimate history.
- **Actuals** for each done task: actual minutes, the estimate it had, its `close_reason`, and
  the files changed (`git log` for the commits that cite the task id, when there are any).
- **In-progress tasks:** elapsed minutes and holder.
- The project calibration block (§7.3), and this swarm's own running ratio so far.
- The instruction: re-estimate every task that is **not done**. For an in-progress task, give
  the *total* minutes, not the remaining ones. Give a one-line reason for each change. Keep an
  estimate when the evidence does not say to move it.

### 8.4 Output and apply

- **Schema** (strict): `{"estimates":[{"id":string,"minutes":integer,"reason":string}]}`.
- **Validator:**
  - every id is a not-done task in the set;
  - `minutes` is within 1–1440;
  - no id appears twice.
- **When the validator rejects:** one repair turn, as polish gets. A second rejection keeps the
  old estimates and logs an `error`.
- **Apply:** for each estimate that changed, `br update <id> --estimate <m>`, an
  `estimate-history` line, and one `SwarmLogEntry` of a new kind, `.reestimate`, with the wave
  and the count of changes.
- **After apply:** the ETA recomputes.
- **Misses:** a task the estimator left out keeps its estimate. A task that closed while the
  estimator ran is ignored.
- **Mid-run edits:** a task changed by a new intake's `editTask` while the swarm runs takes that
  intake's estimate (§7.2), and the next re-estimate sees it.

## 9. Display

### 9.1 Mac

- **Task node / card / row** (Graph, Board, Outline): an estimate badge.
  - Not started: "~25m".
  - In progress: "18m / ~25m". The badge turns orange once elapsed is more than the estimate.
  - Done: "32m (est ~25m)".
- **Graph wave bands:** the band label reads "Wave 2 · ~40m". That is the simulated span of the
  wave, from its first projected start to its last projected finish.
- **Inspector:**
  - estimate (editable in review), elapsed, actual;
  - projected start and finish;
  - the estimate history with reasons (re-estimates are labelled by wave).
- **Review bar:** "~2h 40m at 3 agents". The popover holds:
  - the critical-path floor ("fastest possible: ~1h 50m");
  - the number of tasks with no estimate;
  - the calibration used.
- **Launch sheet:** next to the cap stepper, "~2h 40m". It updates as the stepper moves.
- **Released bar / `TaskGauge`:** "~1h 50m left · done ≈ 4:40 PM · re-estimated after wave 2".
  - While paused: "~1h 50m of work left · paused".
  - While a re-estimate runs: "re-estimating…".
- **Swarm header chip and popover** (`SwarmAnnotations.swift`): the project ETA and "wave 3 of 5".

### 9.2 Phone

- **Review wave map** (`ReviewWaveMap*.swift`):
  - each task shows "~25m";
  - each wave header shows its span;
  - the header shows the project ETA at the default cap.
- **A new released-progress card** for a released intake with a swarm. It holds:
  - the project ETA (duration and clock time);
  - "wave n of N";
  - "re-estimated after wave n";
  - a wave list. Each wave expands to its tasks with status and their badge text (§9.1).
  - Read-only.
- **Wire:**
  - `WireSwarm` gains `etaMinutes`, `etaAt`, `currentWave`, `waveCount`, `reestimatedAfterWave`
    and `reestimating`.
  - A new `WireReleasedTask` list (id, title, wave, status, estimateMinutes, elapsedMinutes,
    actualMinutes) goes on the released-intake payload.
  - Every new field is optional, so an older app decodes as today.
- **Cadence:** pushed on the same events that change the ETA (§5). It is never pushed per tick.
  The phone counts down locally from `etaAt`.

## 10. Code shape

- **IntakeKit (pure, unit-tested):**
  - `ProjectETA` (simulation and critical-path floor);
  - `TaskActuals` (log → minutes);
  - `EstimateCalibration`;
  - `WaveProgress` (current wave, completed waves);
  - the `reestimate` prompt, schema and validator.
- **FlightDeck:**
  - `Reestimator` (runs the seat, applies the results);
  - the wave-completion hook in `SwarmService.applyProjections`;
  - `BeadWriter` `-e`/`--estimate`;
  - `GraphSnapshot` decodes `estimated_minutes`;
  - an `ETAProjection` that the bars, chips and wire read.
- **Phone:**
  - `ReleasedProgressModel` and its view;
  - wave-map badges;
  - render tests in the style of `IntakeRenderHarness`.

## 11. Constraints

- Tests run through `./scripts/test-unit.sh`. Pure models get unit tests. Views are thin.
- **Perf (CLAUDE.md rule):**
  - Measure the simulation live on a LarkOS-sized set (about 150 tasks). Target: under 5 ms
    per run on the main thread.
  - Measure the ETA push rate to the phone during a real swarm run. Expect pushes only on
    events.
- No new packages.
- UI text says "task" and "Flight Control", never "bead".
- Older `intake.json` files and change sets without estimates decode unchanged (`nil`).

## 12. Left to the builder, and follow-ups

**Left to the builder:**

- Badge styling and colours, and the exact rounding thresholds (inside §5's rule).
- Whether the swarm log parse is cached per swarm or re-read on each event.
- The exact text of the prompt and the rules.

**Follow-ups (log in `docs/FOLLOWUPS.md`):**

- Critical-path-first dispatch in the swarm.
- Modelling account headroom in the simulation.
- An estimate-accuracy report built from `estimate-history.jsonl`.

## 13. Calls I made (please check)

1. **Project ETA:** swarm simulation, not the wave sum. The popover shows the critical-path
   floor (§6).
2. **Estimates:** wall-clock minutes for one agent from claim to close, stored in `br`'s native
   `estimated_minutes`. A pause does not stop the clock, because running agents keep working
   (§7.1).
3. **The estimator** is a separate headless seat on the intake's encoder config. It is not a swarm
   agent, and it never takes a swarm slot (§8.2).
4. **Out-of-order waves:** each wave fires a re-estimate once, at its own completion. Detection
   uses the live task set. No re-estimate runs once nothing is left unfinished (§8.1).
5. **Re-estimates apply without review.** They are logged with reasons (§8.4).
6. **No overrun trigger:** a task that runs far past its estimate does not trigger an extra
   re-estimate. Only wave completion does, as asked (§8.1).
7. **Not modelled:** account headroom and hand-offs. Overrun picks them up (§6).
8. **`.allReady` swarms** get no project ETA (§4).
9. **Calibration** from this project's history feeds the first estimates and every re-estimate,
   once 5 or more tasks have both an estimate and an actual. Each actual is compared with the
   estimate the task had when it was claimed (§7.3).
10. **Task scope:** only the tasks the release created take swarm slots and define waves. Outside
    tasks that block them count as outside work, and an open one with no estimate makes the ETA
    a labelled floor (§6).
11. **Per-intake storage:** the estimate history and the re-estimated waves are kept on the
    intake, not the swarm (§7.3, §8.1).
