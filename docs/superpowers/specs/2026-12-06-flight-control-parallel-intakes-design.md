# Flight Control: parallel intakes, an integrator, a coordinator, and Flight Deck's own locks

Status: approved 2026-12-06. §4 (locks) and one line of §6 amended 2026-12-07, with Phase 2. §2 and §3
(lanes and landing) amended 2026-12-15, with Phase 3.

## Why

On 2026-12-06 a project's History intake read **Executing** on the phone with nothing running. Its
only ready task was ranked first by the project's swarm and never claimed. That swarm had been
started by a later release, and its filter named only that release's tasks. The History swarm had
stopped itself earlier with "nothing left to do" while its work waited on an outside gate. Nothing
restarts a stopped swarm, and a project can have only one. The same failure was diagnosed on
2026-12-04 and recorded in `docs/FOLLOWUPS.md` ("Released work is staffed only at release"). It was
not fixed.

The 2026-12-04 reliability audit (`flight-deck-audits/2026-12-04-flight-control-reliability/`,
outside the repo) measured the cost. 19.8% of 4,540 stall-hours had a cause that was not legitimate:
ready work went unclaimed while capacity was free. It found claims held for 16 to 27 days with no
lease, and states that showed "Executing" or "Blocked" with nothing running.

Coordination through Agent Mail (`am` 0.3.35) is the other half of the problem. A survey of every
session on this Mac (2026-12-06) found these faults:

- **Releases fail.** 13 of 33 reservation releases failed while `am`'s server was down. The failure
  is silent, because stderr is discarded.
- **Locks outlive their tasks.** Agents choose their own TTLs. 554 reservations were set for 8 h and
  263 for 12 h, and locks on closed tasks blocked other agents for days.
- **The guard can't identify tabs outside tmux,** so it refuses their commits. Agents then bypass it
  with the mode its own error message advertises.
- **Locks ignore branches.** An integration merge on one branch was refused because of a hold on
  another branch. That forced a bypass rule on 2026-12-05.
- **Shared mode doesn't work.** A "shared" reservation added beside an "exclusive" one does not
  replace it.
- **Mail is unread.** 3 of 54 recipients ever read a message. Real replies go through Flight Deck's
  peer messaging.
- **Every project shares one store.** A machine-wide lock made parallel agent starts collide. They
  now start one at a time, about 2 s apart.

In practice, integration and coordination between parallel streams is done by hand. A hand-run tab
merges branches through a gate queue, relays lock-release requests and keeps lane rules. The hand
process has a recorded history of unowned integration steps and stalled queues.

## Intent

Several intakes in one project run at the same time, each with its own swarm. They don't corrupt
each other's work, and likely conflicts are found and handled before they cost hours. When a second
intake starts, Flight Deck staffs the integration and coordination roles itself. Flight Deck owns
identity, locks and the commit guard, and the `am` dependency goes away. Every intake's displayed
state tells the truth about whether work is happening.

## Decisions the maintainer made

1. **One swarm per released intake (option B).** This supersedes "at most one swarm per project" in
   the L3 swarm spec (`2026-10-04-flight-control-l3-swarm-design.md` §2) and the audit's
   one-swarm-per-project execution model.
2. **A branch and worktree per swarm, landed by an integrator (option C).** The integrator and a
   coordinator are spun up automatically when a project has more than one live intake.
3. **The newcomer branches.** A swarm already running on the shared main checkout stays there,
   unchanged. Each swarm that starts while another is live gets its own intake branch and worktree.
   Nothing moves mid-flight. (2026-12-06, consistent with the 2026-11-25 direction: "I don't want to
   go all-in on worktrees.")
4. **The integrator lands a branch at the end of each wave** of that intake's tasks. Landing does
   not happen per task or only at the end of the intake. (2026-12-06)
5. **The coordinator flags conflicts early and acts, then tells.** It may hold a task, add an
   ordering dependency between two intakes' tasks, and message the agents involved. Every action is
   logged and can be undone. It asks the maintainer only when a conflict is a product choice between
   two intents. (2026-12-06)
6. **Reservation leases (audit pillar 2) and honest states (audit pillar 4),** including a visible
   Unstaffed state. (2026-12-06)
7. **Replace Agent Mail entirely.** Flight Deck owns identity, locks, the commit guard and
   messaging. Enabling the replacement removes `am`'s hooks from the project. (2026-12-06)
8. **Earlier rulings stand:**
   - Tabs that Flight Control does not manage get a bypass (2026-12-01).
   - Flight Control swarm agents never bypass (2026-12-05).
   - A hand-run integration tab may bypass for merges that only carry other branches' committed
     content, and logs each one (2026-12-05).
   - No locks finer than a file. "Get ahead of conflicts while still doing things in parallel"
     (2026-11-25).
   - Shared main stays the default for a single intake. Worktree mode needs an integrator that
     serializes merges, runs the suite and sends failures back. Infrastructure stacks come in three
     options (2026-09-28, `docs/FOLLOWUPS.md` "Level 3 swarm: branch strategy").

## Goals

- **G1. Each intake has its own swarm.** Its staffing, pause, stop, cap and state are its own. No
  intake is ever served by, or blocked behind, another intake's swarm.
- **G2. Swarms that are not on main work on an intake branch in their own worktree.** The integrator
  brings each wave to main through the project's gate.
- **G3. Likely conflicts between intakes are found before the work collides,** at release, at claim
  and at the first edit. They are acted on without the maintainer unless a product choice is needed.
- **G4. A lock lives exactly as long as the work that holds it.** No agent picks a TTL, and no lock
  outlives its task or its tab.
- **G5. Every intake shows an honest state:** Executing only while a live agent is busy on its work.
  Every stuck state raises attention within the audit's SLAs.
- **G6. `am` is not needed** on the Mac or in a project for any Flight Control feature.

## Non-goals

- A worktree per agent or per task. Agents inside one swarm share that swarm's checkout, as they do
  today.
- Locks finer than a file.
- The audit's typed retry policy (pillar 3) and journal (pillar 5), except where this design needs a
  piece of them. Each section names those pieces.
- Replacing `br` as the task store.
- Pushing to a remote. Landing ends at the local main branch.
- Migrating a running swarm from main to a branch, or from a branch to main.

## Anti-goals (failure even if it technically works)

- Two agents edit the same file in the same checkout without either of them knowing.
- A lock is still held after its task closed or its tab died.
- The integrator lands a red build on main, or lands while a main-checkout agent has uncommitted
  edits in a file the landing changes.
- The coordinator holds so much that the project runs one task at a time. A hold that serializes
  more than the conflict needs is a bug.
- An intake reads Executing while nothing runs, or reads as another intake's swarm.
- Any block message tells an agent how to get around the guard.
- The coordinator makes a product decision on its own.

## Constraints and facts the design relies on

- **Swarms are keyed by project path throughout:**
  - the `SwarmService.records` and `controllers` dictionaries (`SwarmService.swift:98, 108`);
  - `launch` refuses when the project already has a live swarm (`:138-157`);
  - the wire's `FleetEvent.projectSwarm(project:swarm:)` (`FleetKit/FleetEvent.swift:30`);
  - the `swarm.pause/resume/stop {project}` commands (`FleetKit/Frames.swift:453, 771, 1056`);
  - the phone's `FleetModel.swift:916`, the CLI's `IntakeCommands.swift:81`;
  - `IntakeSwarmSlot`, `ProjectHeaderRow` and `IntakeService+Execution.swift:86-92`.
- **The filter loses track of intakes.** `SwarmFilter` is `.intake(id, tasks)` or `.allReady`
  (`SwarmRecord.swift:14-24`). `admit` keeps the first intake's id and appends task ids
  (`SwarmController.swift:215-224`), so a widened swarm forgets which intakes it serves.
- **A swarm stops itself while work waits.** It stops with "nothing left to do" when nothing is
  claimable, waiting or active, and tasks that wait on a gate don't count
  (`SwarmController.swift:183-188`, `SwarmPlanner.swift:28-33`).
- **Staffing happens once.** `staffRelease` has a single caller, at release
  (`SessionStore.swift:3129`).
- **Executing means only "something is ready".** `IntakeDisplayStatus.derive` returns Executing when
  a task is ready and the project's single swarm isn't paused (`IntakeDisplayStatus.swift:84-88`).
- **Claims are `br update <id> --claim --actor <name>`** (`SwarmBackend.swift:87`). Two swarms
  cannot claim the same task.
- **Agent Mail is reached only through the `am` CLI.** The calls are:
  - identity boot: `am macros start-session` (`FlywheelCoordinator.swift:128-146`);
  - reads: `am agents list` and `am reservations --all` (`FlywheelReadCommands.swift:56-78`);
  - release: `am file_reservations release` (`SwarmBackend.swift:106`, `HandoffHost.swift:79`,
    `IntakeDelivery.swift:105`);
  - mail: `am mail send` (`IntakeDelivery.swift:72-78`);
  - hooks: `am guard install` and `uninstall` (`FlywheelSetup.swift:31-36`,
    `FlightControlDisable.swift:45`);
  - guard-text parsing (`AgentOutputSignal.swift:105-116`).
  The task prompt tells agents to reserve the files they will edit (`TaskPrompt.swift:38-46`). The
  guard is a 1,215-line Python pre-commit hook that reads `am`'s JSON archive.
- **Contested is a relation, not a status** (L3 swarm spec §7). It shows on rows and in the Observe
  drawer through `HeldReservation` and `Contest` (`ContestedRelation.swift`). Whatever replaces
  `am` must feed the same relation.
- **A tab can run in a worktree** while staying filed under its project
  (`createSession(…, transcriptDirectory:)`, `SessionStore.swift:4232-4245`).
- **Flight Deck can see edits as they happen.** It reads Claude's `PreToolUse` events through
  `HookEventWatcher`, and Codex's `fileChange` items from the app server
  (`CodexNativeDialogs.swift:56`). A Claude hook can deny the tool call. Whether a Codex swarm agent
  can be stopped before a file change depends on its approval policy. Grok and Gemini edit
  reporting is unverified.
- **Waves already exist.** The ETA design computes them per intake (`2026-11-19` spec, call 10).
  The swarm wire carries `currentWave` and `waveCount`.
- **A new worktree needs ignored files copied in.** In this repository that means `scripts/local.env`,
  `build/hostd-release` and the `vendor/*-artifacts` folders. Without them the build fails (seen
  2026-12-05).
- **The main branch is checked out in the main checkout,** so no other worktree can check it out.
  Landing must therefore update main inside the main checkout.
- **Name clashes:**
  - "integrator" is already a planning-round seat (`docs/HANDOFF-flight-control.md:144`);
  - `IntakeState.parked` already exists (`IntakeStatePill.swift:73`);
  - user-facing text says "task", never "bead", and "agent", never "seat" (`TerminologyGuardTests`).

## The design

### 1. Swarms per intake, kept alive by a reconciler

**Identity.** A swarm is keyed by `(project, intake)`. `SwarmRecord` gains:
- `intake: UUID?` (nil for a Run Tasks swarm with no intake);
- `lane: .main` or `.branch(name, worktree)`.

At most one swarm per intake, and at most one swarm per project with no intake.

**Membership is a query, not a frozen list (audit R-07).** A swarm admits:
- the intake's own open tasks; and
- the open, non-gate, transitive prerequisites of those tasks that no other live intake owns.

A prerequisite added in `br` after release is picked up. A prerequisite two intakes share goes to
the intake that released first.

**Stamping.** Today membership is only the intake's `release.idMap`, plus what the
`ReleasedTaskWatcher` reads of dependencies (`ReleasedTaskWatcher.swift:170-178`). No task carries
its intake. Release now stamps each task's `external_ref` with `fd:<intake>:<tempId>`, and existing
released intakes are backfilled from `idMap` on first launch. The stamp is what makes membership a
query, and it is what the audit's idempotent release keys on.

**Ready means ready in this checkout.** `br ready` says a task is ready once its blockers close. A
blocker closed on another lane is not yet in this lane's checkout, so a lane task waiting on it would
start without the code it waited for. A task is therefore *admitted as ready* only when each of its
closed prerequisites is also *visible*: the commit that closed it is an ancestor of this lane's
HEAD. The commit is the tip of the closer's branch when Flight Deck sees the close (§2, change 7).

This applies in both directions:
- A main-lane task ordered after a branch-lane task becomes ready when that branch's wave has
  landed.
- A branch-lane task ordered after a main-lane task becomes ready when the lane has back-merged past
  that commit.

The reconciler states the reason ("waiting for <task> to reach this branch"). To keep those waits
short, Flight Deck back-merges main into a lane between waves whenever a lane task waits only on
visibility and the merge touches no path a lane agent has uncommitted edits in. That is the same
check landing uses (§3).

**The reconciler (audit pillar 1, adapted).** One supervisor per Mac, owned by the app. It runs at
start, every 20 s, and on every task-store or swarm event. Its desired state: every released intake
with open work has a swarm, and every ready, admitted task has a live agent or a stated reason.

What it does:
- **Launches the swarm** for an intake with ready work and no swarm. This replaces the one-shot
  `staffRelease` and covers a gate closing, a need being met and a task being reopened.
- **Parks instead of stopping.** A swarm whose remaining work all waits on gates or needs goes
  `idle(waitingOn:)`. It frees its agents but keeps its record, and the reconciler wakes it when
  anything becomes ready. The self-stop on "nothing left to do" only applies once every admitted
  task is closed.
- **Answers why.** `flightdeck swarm why <task>` gives the one-line reason a task isn't running.
- **Owns task leases and lock leases (§4),** keyed by task and agent, not by swarm instance. A stop
  or relaunch therefore never orphans a claim (audit SX-12).

**Capacity.**
- Each swarm keeps its own cap (`autoCap` per intake, from its waves).
- An optional project cap bounds the sum across swarms.
- Account pools stay shared through the existing allocator.
- An agent is never reused across swarms, since swarms may sit in different checkouts.

**Surfaces.**
- The wire event becomes `projectSwarms(project, [WireSwarm])`, and each `WireSwarm` carries its
  intake and lane.
- The `swarm.pause/resume/stop` commands take a swarm id. The project form remains as "all swarms"
  for older phones.
- The intake card and phone row show their own swarm. An intake never shows another intake's swarm
  as its own (audit SX-08).
- The project header sums them: "2 swarms · 7/12 agents".

### 2. Lanes: main for the first swarm, a branch for the newcomers

#### Amended 2026-12-15 (Phase 3)

These changes were approved with the Phase 3 plan
(`docs/superpowers/plans/2026-12-15-fc-parallel-intakes-phase3.md`). Some were ruled on again during the
build and are given here as ruled and built. They win over the rest of this document, and over the plan.

1. **A project needs a one-time setup before its intakes get branches:** what to copy into a new worktree,
   and the test command. Flight Deck proposes both and the maintainer approves them once. **Until then a
   second intake shares main, as before,** and its card says so. Waiting for the setup could leave released
   work idle overnight.
2. **The setup and test commands run only after their exact text is approved on this Mac.** They are in
   `.flightdeck/lanes.json` in the repository, so anyone who can commit could change them. A changed command
   asks again. Landings wait until then. **The approval covers four texts,** each as the file has them:
   `setup`, `gate`, `failurePattern` and `main`. The pattern decides whether a red branch is let through (a group
   that is the same text for every failure turns a branch's failure into main's), and `main` where branches
   are cut and land. The approval screen shows all four, and says that the commands run with the user's own
   rights, outside an agent's sandbox, by themselves after each wave. The tests' environment leaves the control socket
   variable out; that does not close the socket (`flightdeck` finds the default one), which is in FOLLOWUPS. Only an
   approved `main` is acted on: while the settings wait for approval nothing is merged into a lane from it, noted as
   landed on it or retired because of it; the same while the settings are gone (file deleted, `gate` empty), since git's
   default is not what was approved either. With no `main` in the file, the screen says which branch Landing updates now.
3. **Files are copied, never linked,** as clones that take no space until they change. git shows a link to an
   ignored folder as untracked. `.beads` and `.git` are never copied. The proposal comes from what git ignores
   and from the project's scripts, not from earlier build failures.
4. **The folder has the intake's id too:** `<repo>.fc/<slug>-<id8>`. Two intakes can have one title.
5. **The main branch is part of the settings,** and a lane is cut from its tip, never from whatever is
   checked out: that may be unfinished work. A main branch that does not exist is an error.
6. **A swarm that is started again keeps its lane.** A worktree that somebody deleted is made again from its
   branch, which may have the only copy of the work. A stopped main swarm whose agents still have open tasks
   in the main checkout stays there.
7. **A task's closing commit is the branch's tip when Flight Deck sees the close,** kept in Flight Deck's own
   file, because `br` has no place for it. It can only be later than the real commit. An amended or rebased
   commit is followed. One that is on no branch any more holds nothing.
8. **No hook changes, and no `FD_LANE`.** In a worktree `br` uses the main checkout's store by itself, and
   landing always keeps main's `.beads`. Where the project ignores `.beads`, the worktree gets an empty one, or
   `br` would take the first `.beads` in a folder above. `BEADS_DB` is still set.
9. **A sandboxed Codex agent may write main's `.beads` from a lane, and none of the git folders.** So it asks
   before each commit, as on main. Codex protects one of those folders on purpose.
10. **A swarm in a lane does not finish with uncommitted files in its worktree, or with it on another branch.**
    It pauses and names them.
11. **A finished lane's folder goes to the Trash,** and only then is its branch deleted. No check sees every
    kind of work. The disk space comes back when the Trash is emptied.
12. **The *selected lanes* stack is left out.** Shared and one for each lane are built. The shared stack is
    used in turns only if the settings give it a name.
13. **A project whose agents use worktrees of their own gets no branches,** unless the person sets them up
    anyway. Two worktrees used in the last 7 days, each naming a different task of the project, are the sign.
    Flight Deck's own worktrees (`<repo>.fc/`, branches `fc/…`) never count. A branch of ours there would go
    round the merge that the agents do themselves. The rule is a guess, and it errs to the safe side: a project
    that is not recognised is offered branches, which a person must approve. The agents' prompt then says that
    the locks cover the main checkout only.
14. **The person can stop using branches** (Stop Using Branches). New intakes share main again. Intakes that have
    a branch, or are getting one, keep an approval of their own, so that their work still lands. After a stop,
    a changed command can be approved for those branches only, and never makes a new one.
15. **Set Up Anyway and Withdraw Approval.** The first approves branches in a project that is held back by the
    rule in 13. The second takes back an approval made before the agents had worktrees of their own, so that it
    does not serve again the day they stop.
16. **A stopped agent that waits is woken only when the code it waits for is in its own checkout** (`WAITING:` and
    `BLOCKED:`). `br` calls a task closed the moment any agent closes it, on whatever branch, so in a lane that
    is not enough: until the work has landed, or been merged into the lane, the agent keeps waiting. A project
    with no lane asks git nothing. **A landing that drains does not wait for such an agent for ever.** Main comes
    into the lane for it while the landing drains, by the same rule (only for a task that its line names or its task
    depends on, and not while another agent of the lane works), and never once the lane's tip is taken. When
    every agent that is left has stopped and one of them waits for an open task of this same lane, the landing is
    taken back so that claims go on, and does not begin again while that holds. When every agent left has stopped,
    the wait rings after 30 minutes and says who waits for what, also across two branches. For a `WAITING:` agent the
    first ring is later, at about 75 minutes: each look-again that the agent is asked for (15, 30 minutes, then 1, 2 and
    4 hours) is a new report and starts the 30 minutes afresh, so it can ring again after a later look. A branch with no
    landing rings once for each standstill.
17. **A swarm that paused itself over its lane or its landing stays paused after a restart,** with its banner.
    Only the pause that an older restart made turns back to running.

#### The lanes

- **Choosing a lane.** A swarm takes the main lane when no other swarm in the project is live
  (running, paused or idle). Otherwise it takes a branch lane. A lane never changes once chosen.
  When the main-lane swarm finishes, branch lanes stay where they are. The next new swarm takes main
  only if no other swarm is live at that moment.
- **The branch.** It is `fc/<intake-slug>-<id8>`, made from main's tip when the swarm launches.
- **The worktree.** It sits at `<repo-parent>/<repo-name>.fc/<intake-slug>-<id8>`: next to the repo,
  outside it, and never inside another session's worktree folder.
- **The worktree recipe.** A per-project Flight Control setting lists the ignored paths to copy
  into a new worktree, plus an optional setup command (changes 1 to 3). For this repository that is
  `scripts/local.env`, `build/hostd-release` and `vendor/*-artifacts`.
- **Agents.** They open in the worktree, filed under the project
  (`createSession(…, transcriptDirectory:)`). The task prompt names the lane: "You are working on
  branch fc/… in <path>. Commit there; never switch branches."
- **One task store, in the main checkout.** Flight Control projects keep `.beads/issues.jsonl` in
  git, and `beads.db` is ignored. The beads-sync pre-commit hook (`FlywheelSetup.swift:125-146`)
  stages `.beads` on every commit, and a lane's copy of it is old. Landing it would conflict, or roll
  main's task state back. So:
  - Every `br` call, the agents' and Flight Deck's own, reads and writes the main checkout's store
    (change 8).
  - Landing always keeps main's `.beads` (§3 step 2). Any `.beads` change on a lane is dropped,
    never merged.
- **Infrastructure stacks.** The per-project setting has the three options from the 2026-09-28
  ruling:
  - *shared* (the default): one stack runs from the main checkout. Using it is a lock on a resource
    token, `stack:<name>` (§4), so two lanes never drive it at once.
  - *per worktree*: the recipe's setup command starts a stack with ports from a per-lane offset.
  - *selected lanes*: per worktree for the lanes named, shared for the rest. Not built (change 12).

### 3. The integrator: landing each wave

#### Amended 2026-12-15 (Phase 3)

As for §2. Where the plan and these differ, these are what was built.

1. **When a wave closes, the lane finishes what is running, starts nothing new, then lands.** Tasks of the
   next wave can be running already, and landing at once would put half of them on main. Waves that closed
   meanwhile land together.
2. **The last wave lands before the intake reads Completed.** A swarm used to stop when its last task closed,
   so that wave would never have landed. A lane that was stopped by hand with every task closed lands when a
   person presses Retry.
3. **The Integrator tab opens when it is first needed:** a conflict, or a failed test run. Most landings need
   no judgment. It is Claude unless a routing rule picks an agent that can do the work. agy and a Codex
   without full access cannot, and are replaced by Claude.
4. **A failed test run is repeated once, and only what fails twice counts.** Main is tested only after that,
   not for each landing. A clean landing costs one run.
5. **A branch passes by itself only on a run that exits with 0.** The plan let two red runs that share no
   failure pass, which would pass every broken branch whose failure text varies. Now there is a third run,
   and then the Integrator decides.
6. **The Integrator may not pass tests that did not run.** If a full disk or a failed build stopped them
   early, a person decides. Its answers name the question they are about, because a late one could let another
   merge through.
7. **The test command is always `/bin/sh` syntax.** A project shares it, and people have different shells. One
   that uses `kill 0` must be the whole command. What a run leaves behind is ended. The limit is 3 hours of
   time awake.
8. **A landing never refuses an agent's commit.** As written, it would wait for an agent to commit a file
   while its own lock refused that commit. It stops only *new* edits of its files, in the main checkout, for
   at most 30 minutes. The one exception is not the landing's hold but its leftover: when git stops halfway
   while it updates main's checkout (the app quits, git is killed), nothing lands in the project until each
   file is as main has it, and a commit by an agent of a swarm that contains one of those files is refused. They are untested code. See 15.
9. **Safer git options than a plain `--ff-only`,** which can overwrite an ignored file, leave conflict markers
   in a file somebody is editing (with git's autostash on), or move the wrong branch.
10. **If main moves during the tests, the merge is made again, and tested again only if main changed the
    landing's files.** A merge that was let through because main itself was red is always tested again.
11. **More limits than the three attempts,** so that no landing goes round for ever: 3 conflicts, 5 rounds of
    fixes that still fail, 2 hours for an answer of the Integrator.
12. **A halted landing does not hold the lane's claims, nor does one that waits for a person.** The lane works
    on, and the next wave or a Retry starts the landing again. A stop overnight must not idle the intake. The
    cost: the branch moves further from main before it lands.
13. **A red main is reported by Flight Deck itself,** as a task in the intake that works on main, or as a need
    if there is none. The landing does not wait for it.
14. **`landing retry` obeys the setting "Agents in tabs may manage Flight Control".** The Integrator's answers
    do not, but they count only from that project's Integrator tab, or from a person.
15. **A landing that git stopped halfway in main's checkout waits for people, not for itself.** Before git begins,
    the landing saves the files it will change. If it is cut short, each of them is compared with main until all
    are as main has them, and Flight Deck changes none of them. It finds them with git's own status on a private
    copy of the index, so the checkout's index is never written. The card says what to do for each kind of file,
    and never to commit them. It goes on by itself afterwards.
16. **A test run says something only about the files it ran on.** If tracked files changed meanwhile, or a tab was
    at work in the landing folder, it is run again, once, and the second time the landing halts and says who was
    there. A run that an app swap left unwatched is run again with no limit.
17. **A landing that stops says why, and says what to do.** Four causes end by themselves (settings approved
    again, swarm running again, branch back, files put right). The others wait for Retry.

#### The landing

**When it exists.** Flight Deck spawns the integrator when a landing first needs it (change 3), and
retires it when the last branch lane has landed and finished. It is one agent tab per project,
routed like a task with kind `integrate` (default Claude). In the UI it is called the **Integrator**,
and only in execution surfaces. Code types use the `Landing` prefix (`LandingQueue`, `LandingRun`)
to avoid the planning seat's name.

**The landing queue belongs to Flight Deck, not the agent.** The queue, the order, the gate run, the
checks and the final update of main are code. The agent is used for what needs judgment: resolving
a merge conflict so that both sides' intent survives, and reading a red gate to send the failure to
the right task.

**When a branch lane's current wave closes:**

1. **The lane holds new claims** ("Landing wave 2"). Agents finishing other work carry on. A wave
   end is a natural barrier, because the next wave depends on this one.
2. **Flight Deck builds the merge.** In the project's integration worktree (`<repo>.fc/_landing`, on
   a detached HEAD), it makes merge commit M: main's tip merged with the lane's tip. `.beads/` is
   always taken from main (§2).
3. **Conflicts.** If the merge conflicts, the integrator gets the conflict, both tasks' descriptions
   and both intakes' plan sections. It resolves the conflict, and Flight Deck commits M.
4. **The gate.** Flight Deck runs the project's gate command in the integration worktree. The gate
   command is a per-project setting, pre-filled from the repo's test scripts.
   - **Compare against main.** Main-lane commits are not gated, so main itself can be red. A branch
     that failed twice is therefore compared with a baseline: the same gate on main's tip, cached per
     main commit. Changes 4 and 5 say what passes.
   - **Main red.** When the baseline is red, Flight Deck tells the main-lane intake ("main has
     failed the gate since <commit>") with a task in that intake (change 13). A
     lane is never blamed for a failure main already had.
   - **No main-lane intake.** If main is red and no intake is on the main lane, the failure goes to
     the maintainer as a need.
5. **A red gate.** The integrator reads the failure and assigns it. It reopens the responsible task,
   or files a new task in the lane's intake, with the failing output, and the lane resumes claiming.
   Landing is retried as soon as that fix closes.
6. **A green gate, then landing in the main checkout:**
   - Flight Deck takes a landing lock (§4) on every path M changes relative to main. It stops new
     edits only (change 8).
   - It waits for any main-lane agent with uncommitted edits in those paths to commit.
   - It runs `git merge --ff-only --no-autostash --no-overwrite-ignore M` in the main checkout. Git refuses if a touched file is dirty,
     which is the backstop.
   - If main moved meanwhile, steps 2 to 6 repeat. The gate reruns only if the new main commits
     touch a path in M's diff. The audit's per-unit retry budget applies: 3 attempts, then the
     landing halts with a stated reason.
7. **Back-merge.** Flight Deck merges the new main back into the lane in its worktree. It is a fast
   forward to M when nothing has been committed on the lane since. The lane then resumes claiming.

**The guard and landing.** The integrator never needs a bypass: the landing worktree is no lane, so
the guard accepts every commit made there. This replaces the 2026-12-05
hand-run bypass for Flight Control projects.

**When the intake finishes,** its last wave lands, the lane's worktree goes to the Trash, and its branch is
deleted once `git merge-base --is-ancestor` confirms it is on main.

### 4. Locks: Flight Deck's lock table, with leases

The lock table replaces `am` reservations.

#### Amended 2026-12-07 (Phase 2)

These changes were approved with the Phase 2 plan
(`docs/superpowers/plans/2026-12-07-fc-parallel-intakes-phase2.md`). Some were ruled on again during
the build and are given here as ruled. They win over the rest of this document. A to E are the five
projects that had Flight Control on.

1. **A file's lock is freed when its holder commits that file,** not only when the task closes.
   Agents share one checkout, so the danger is uncommitted work. Holding a busy file for a whole
   task would make the swarm run one agent at a time. Editing the file again takes the lock again.
2. **The first launch of the shipping build edits the git hooks of projects A–E.** It does not wait
   for agents to reach a commit, because that wait may never end. Files are swapped atomically, and
   each changed file is backed up. The maintainer sees a dry run first. It never changes a file git
   tracks, except to restore A's secret scan, which Agent Mail overwrote. Every launch
   looks at every project that is on, and tries again what it could not do. A notification and a mark on
   the sidebar show a project with no guard, or whose hooks do not run.
3. **In project A, git's local `core.hooksPath` points at a Flight Deck folder inside `.git`.** A's
   own hooks folder is tracked, so nothing can be installed there. Every hook passes through to A's
   folder. Task sync stays off in A: its worktrees would each commit a stale task file.
4. **The commit guard refuses only a file another agent holds,** not one the agent does not hold.
   Nothing is held at claim until Phase 4, so the stricter rule would refuse most commits.
5. **Each agent's own pre-edit hook asks Flight Deck for the lock. With no answer in 2 seconds, the
   edit goes ahead.** A busy or restarting app must not stop every agent, and the guard is the
   backstop. The route this section gave for Codex never fires. OpenCode has no such hook.
6. **Silent agents** are nudged at 15 minutes, show Stalled at 30, and lose the task at 60 (rules
   below). Phase 1's "idle for 10 minutes means Stalled" goes away: it came before the nudge.
7. **A blocked agent can wait,** with `flightdeck lock wait`. A wait that could never end, because
   the holder waits on this agent, is refused and names what to commit.
8. **Silence counts only while Flight Deck is running and the Mac is awake.** A restart or a night
   asleep expires nobody.
9. **An API error no longer frees locks.** Flight Deck already retries those turns. The agent shows
   Stalled and keeps its task.
10. **A closed tab returns its task at once, as before.** Its locks stay 2 more minutes.
11. **If Flight Deck is not answering, a Codex agent's commit is allowed.** Codex tabs share one
    process, so the hook cannot tell a swarm agent from a hand-run tab. Another swarm agent's commit
    is refused, but only in a checkout that Flight Deck last recorded as having a live swarm.
12. **A release notice for a holder with no tab becomes a comment on the task.** For a holder with a
    tab, a small edit is a notice and a bigger one is typed in.
13. **No `FD_SESSION`.** The tab variables that already exist identify the caller.
14. **Locks are stored as JSON, not SQLite:** one small file per project, like `swarms.json`.
15. **Some files are never locked:** `.beads`, dependency lockfiles, generated Xcode projects, and
    any pattern added with `git config --add flightdeck.lockExempt '<glob>'`.

**Known gaps:** an edit made by a shell command (`sed`, a generator) takes no lock. OpenCode was to
be covered by the guard alone, but as built the guard does not recognize its commits
(`docs/FOLLOWUPS.md`).

**The lease rules.** The first row that matches wins. Any output resets the clocks, except the one
that counts failing requests.

| The agent | Rule |
|---|---|
| Said BLOCKED and its process has not ended, or is being handed off | Nothing is counted |
| Its process ended | The task returns after 2 minutes. This needs a real check of the process: a missing status is not enough |
| Is at a dialog | Stalled at 30 minutes. This time has its own clock and never counts toward returning the task |
| Is out of usage | Stalled until its limit resets, unless it is mid-turn. No alert. It keeps its task |
| Has requests that keep failing | Stalled at 10 minutes, alert at 30. It keeps its task |
| Is working | It keeps its task. No-output time counts only here: Stalled at 60 minutes |
| Is silent | Nudged at 15 minutes, at most 3 times a task. Stalled at 30. The task returns at 60, if the next two rules allow it |

**Silence alone never takes a task.** A nudge must really have been delivered, at least 2,700 counted
seconds earlier in the same silent spell. The one exception is an agent that had all three of its
nudges in earlier spells. A nudge still waiting to be typed is not delivered, and time when the agent
cannot be reached does not count toward the 2,700.

**Silence takes nothing from an agent whose words Flight Deck cannot read,** because it may have said
BLOCKED. It shows Stalled and keeps its task.

**After two returns of one task in a swarm, the task is held.** Its intake shows Stalled while the task is
ready. The hold ends when `br` shows that the task changed, or when a person resumes the swarm. A
relaunch of the app does not end it.

**The locking rules.**
- **A committed file is freed after two clean git readings at least 5 seconds apart.** A `git stash`
  makes every agent's files look clean for a moment.
- **A sandbox that blocks the socket allows the edit and the commit.** It is not "Flight Deck is
  down": asking again would never work, so every commit would be refused for good.
- **`:/path` means "from the top of the checkout"** in lock commands. A refusal suggests its command
  that way, because the agent may be in a subfolder.
- **An agent of a live swarm that has no task can still be refused** a file another agent holds, until
  the swarm stops, whether it finished its task or lost it. It can lock none. If Flight Deck took the
  task for its lease, the agent is told so once its tab is awake and idle; no tab is woken for that.
- **A refused commit marks the agent Contested,** as a refused edit does. Any commit of its own that is
  allowed clears that mark.
- **Codex agents are not reused for a second task.** A Codex tab's new conversation has no edit hook.
- **A Codex command acts only for the tab that has its thread.** With no such tab, it is never refused,
  and it cannot add or release a lock.

**The claim rule.** A task whose claim fails is skipped for 60 seconds, doubling to 10 minutes. On a
retry, it is claimed before its agent is woken or cleared.

**The hook rules.**
- **A user's own `pre-commit` is never renamed.** It may read its own name, or call itself. Such a
  project gets A's layout (change 3) instead, as does any with `core.hooksPath` set.
- **A's layout is refused where it could silence a hook:** if a conditional include (`includeIf`) sets
  `core.hooksPath`, or if it would be the repository's first and the user's login shell sees another
  value than the app does. Such a project has no commit guard until that is put right.
- **What the user changes in the hooks afterwards stays changed.** A launch replaces a Flight Deck script
  only if its text is one that Flight Deck shipped. If its scripts name another hooks folder than git
  does, it rewrites them only when that folder is surely gone and the right one is known; otherwise it
  marks the project.
- **Two launches in a row that die at this work stop it,** until the user lets it try again.
- **A project with A's layout needs no task sync** to count as set up.
- **Hook backups never copy `.git/config`,** which can hold a password. They record only what
  `core.hooksPath` was.

#### The lock table

**Storage.** It is one table per project, owned by the app as single writer: one JSON file each, in
`locks/` beside `swarms.json`, with a version field. A file lock lets only one app instance write.
The CLI and the guard ask the app through the control socket, with a timeout.

**A lock holds:**
- holder (task, session, agent name, lane);
- resource: a repo-relative path or glob, or a token such as `stack:db`;
- mode: `exclusive` or `shared`;
- since, and the lease (below).

Modes change by explicit upgrade or downgrade. A holder has one entry per resource, which fixes the
"shared beside exclusive" fault.

**Scope.**
- **Edit locks belong to a lane.** Two agents in the same checkout cannot hold one file exclusively
  at once.
- **Two lanes may edit the same path,** because that is a merge risk, not an edit clash. The
  coordinator (§5) owns that risk.
- **Resource tokens are project-wide.** A landing's lock covers the main checkout only, because every other
  lane has its own copy of the files (§3, change 8).

**Acquisition: Flight Deck takes locks for the agent.**
- **At claim,** Flight Deck locks the task's footprint (§5). The agent is told what it holds, and is
  never asked to reserve files.
- **At edit time, edit watching widens the footprint.** This uses Claude's `PreToolUse`, and Codex's
  `fileChange` where its approval policy lets Flight Deck see the change first. (Now change 5.)
  - A file that is free is added silently.
  - A file held by another task in the same lane is denied where the harness can deny, with the
    holder's name and a peer-message route to them. Where it can't deny, the conflict is recorded
    as contested and the coordinator is told at once. Either way it surfaces hours before a commit
    would fail.
- **By hand,** with `flightdeck lock add|release|list|why <paths>`. Hand-run tabs and scripts use
  this too.

**Leases (audit pillar 2).** A file's lock ends when the file is committed, or when the claim on its
task ends. Progress is the holder's transcript growing. The amendment above has the full rules.

| The holder | What happens |
|---|---|
| Silent for 15 min | Nudged |
| Silent for 30 min | Marked Stalled, and the maintainer is told |
| Silent for 60 min, and a nudge was delivered at least 45 min before | The claim and its locks return; the tab is kept |
| Working, with no output for 60 min | Marked Stalled. It keeps its claim |
| At a dialog for 30 min | Marked Stalled. It keeps its claim |
| Out of usage, or its requests keep failing | Marked Stalled. It keeps its claim |
| Process ended | The claim and its locks return after a 2-minute grace |
| Tab closed | The claim returns at once, and its locks 2 minutes later |
| File committed | That file's lock is freed |
| Task closed | All its locks release at once |

A hand-off carries the locks over to the new agent atomically. Waiting on a human (a question that
keeps its slot, under the needs spec) keeps the lease but does not count against the cap.

**The guard.** A small pre-commit hook asks the app over the socket (`flightdeck lock check
--staged`). It identifies the committer by the variables Flight Deck already sets in every tab (for
Codex, by its thread), not by tmux.

| The committer | The guard |
|---|---|
| A Flight Control agent, on a path another holder in its lane holds | Refuses, naming the holder and the peer route. It never mentions a bypass |
| A Flight Control agent, on any other path | Allows it, held or not |
| A tab Flight Control doesn't manage | Allows the commit, and logs it if another agent holds one of its files, per the 2026-12-01 ruling |
| Anyone, in the landing worktree | Allows it |
| A swarm agent other than Codex, while the app is unreachable | Refuses, with "Flight Deck is not answering", in a checkout last recorded as having a live swarm. Elsewhere allows it |
| Anyone else, while the app is unreachable | Allows it |
| Anyone whose sandbox blocks the socket | Allows it |

The guard runs only at pre-commit. Where the repository has no hook setup of its own, it goes in the
`hooks.d` chain, run by Flight Deck's own runner. Anywhere else, `core.hooksPath` points at a Flight
Deck folder in `.git`, which runs the guard and passes every hook through to the repository's own
folder. Flight Deck adds no check of its own at pre-push. The `am` pre-push hook broke Git LFS in one
project, and removing it is part of the cutover.

**Identity.** Flight Deck names each agent (the `CopperDuck` style the maintainer already uses to
tell tabs apart) and sets `AGENT_NAME`. There is no boot call and no machine-wide lock. The name is
stored with the session and survives swaps (audit LC-9).

**Messaging.** Intake delivery notices, coordinator messages and "you hold X" requests go through
Flight Deck's peer messaging (`2026-10-21-peer-messaging-design.md`), threaded by task.

**Contested.** `HeldReservation` and `Contest` are fed from the lock table and from edit-watch
denials, not from `am` reads or guard text. The Observe drawer and the row relation are unchanged.

**Cutover: once per Mac, on the first launch of the build that ships it.** (Changes 2 and 3 and the hook
rules replace steps 1 to 3: Flight Deck edits the hooks itself, never runs `am`, waits for no agent,
leaves `.agent-mail.yaml` in place, and looks again at each later launch.) There is no dual path.
The app that ships the lock table no longer contains any `am` code, so every Flight Control project
is migrated in that one launch. The launch runs these steps for each project with Flight Control
enabled, recording progress so an interrupted run resumes:
1. Wait for running agents to reach a commit, or release on the maintainer's word.
2. Release every `am` reservation.
3. Run `am guard uninstall`, remove `.agent-mail.yaml` and the `am` pre-push hook, and install
   Flight Deck's guard.
4. Remove the `am` calls from the app: `AgentMailBootQueue`, the `FlywheelReadCommands` `am` reads,
   the `releaseReservations` paths, `IntakeDelivery` mail and the guard-text regex.

There is no import of old reservations: they are what the cutover clears. Hand-run tabs switch to
`flightdeck lock` or use their bypass.

Projects that turn on Flight Control later get the Flight Deck guard directly. The `am` binary and
its store are left on disk, and the migration names them in its report so the maintainer can remove
them.

### 5. The coordinator: conflicts found early

**When it exists.** Flight Deck spawns the coordinator when a project has two or more live intakes,
and retires it when fewer than two remain. It is one agent tab per project, routed with kind
`coordinate` (default Claude). It has two layers.

**Footprints (Flight Deck code).** A footprint is the set of paths and resource tokens a task is
expected to touch.
- Planning proposes one per task as a new task field, alongside the execution block.
- At release, Flight Deck widens it with `flightdeck index impact`.
- At run time, edit watching widens it.
- The gap between predicted and actual footprints is recorded, so planning's guesses can be judged.

**Forecasts (Flight Deck code).** Flight Deck continuously compares footprints across every
running, ready and next-wave task in the project:
- **The same lane, overlapping exclusive paths:** an edit clash. The swarm itself never claims the
  second task while the first holds the paths. It reads "waiting: overlaps <task> on <file>", using
  `plan(task:block:)`'s existing `.waiting(reason)`. This needs no agent.
- **Different lanes, overlapping paths:** a landing risk. This goes to the coordinator agent as a
  forecast, with both tasks, the paths and each intake's plan sections.
- **The same resource token:** queued at claim, like an edit clash.

**The coordinator agent.** It judges what code can't: whether two intakes change the same contract
in incompatible ways, or merely touch the same file without interfering.

When it judges:
- **Pre-flight,** when an intake is released into a project with another live intake. This is
  before the new swarm claims anything.
- **When a forecast first appears.**
- **When edit watching reports a cross-lane widening.**

What it may do, each through a `flightdeck coord` verb that Flight Deck validates and records in the
project journal:
- **`hold <task> --until <task|landing>`:** the task stays unclaimed until the condition is met.
  One hold covers one task. Holds that would idle a whole lane need the maintainer.
- **`order <before> <after>`:** a `br` dependency between two intakes' tasks, labelled `fd-coord`.
- **`message <task|agent> <text>`:** a peer message to the agents involved.
- **`ask <text> --options …`:** a decision for the maintainer, shown like a need on the intake card
  and the phone. It is used only for a product choice between two intents.
- **`clear <forecast> --reason`:** the coordinator judged it harmless. The forecast stops showing.

**Every action shows on both intakes' cards** with its reason and a one-tap Undo. Undo removes the
hold or edge, and tells the coordinator so it doesn't repeat it.

**Budget.** The anti-goal is serializing the project. If holds and orders it created leave a lane
with no claimable work for more than 10 minutes, Flight Deck raises it to the maintainer and stops
accepting new holds on that lane until they answer.

### 6. Honest states

`IntakeDisplayStatus.derive` takes the intake's own swarm status and lease view, not the project's.
For a released intake with open tasks, the first match wins:

| State | Meaning | Attention |
|---|---|---|
| Blocked | An open task is blocked, or an agent declared itself blocked on one (unchanged) | yes |
| Waiting on you | A need, or a coordinator `ask`, is open | yes |
| Stalled | A lease went stalled (§4) | yes |
| Unstaffed | A ready, admitted task has no live agent and no stated reason (a hold, an overlap, a cap) for longer than 5 minutes | yes |
| Landing | A wave is being integrated, or its gate is red and being fixed | no, unless it stopped or waits for a person (Phase 3) |
| Paused | The intake's swarm is paused by hand | no |
| Waiting on gate | Nothing can start: every open task waits on a prerequisite or a gate, which is named | yes, after 24 h |
| Executing | A live agent is busy on one of the intake's tasks | no |

Completed comes first, as today: "N closed with open items" and "N removed" when that applies.

- **Unstaffed should be rare,** because the reconciler staffs within one tick. It exists so that a
  refusal or a bug shows instead of reading Executing (audit R-05 and LC-17).
- **The audit's stuck-detector SLAs apply:**
  - unclaimed ready work: 5 minutes;
  - an agent that holds a task and goes silent: Stalled at 30 minutes (§4);
  - a claim whose agent has no tab: Stalled at 10 minutes;
  - a pause the system chose: alert at 30 minutes.

### 7. Coming and going

| Event | What happens |
|---|---|
| The first intake is released | Its swarm takes the main lane. No integrator, no coordinator: the same as today, plus leases and Flight Deck locks |
| A second intake is released while one is live | The coordinator spawns and runs pre-flight. The new swarm takes a branch lane, if the project is set up for it |
| A third intake is released | A branch lane |
| A branch lane's wave closes | Landing (§3). The integrator spawns the first time one needs it |
| The main-lane intake finishes | Its swarm stops. Branch lanes continue. The coordinator stays while two or more intakes are live |
| The last branch lane lands and finishes | The integrator retires |
| Live intakes drop below two | The coordinator retires. Its open holds and orders stay, and remain visible and undoable |
| The app restarts or swaps | Restored swarms come back paused until the reconciler's first pass, then resume. Leases and the lock table are re-adopted. Worktrees and the landing queue persist |

### 8. Commands

- `flightdeck swarm ls|why|pause|resume|stop [--intake <id>]`
- `flightdeck lock add|release|list|why|check`
- `flightdeck coord hold|order|message|ask|clear|log|undo` (the coordinator uses these; the
  maintainer can too)
- `flightdeck landing status [project]`, `flightdeck landing log|retry <intake>`, and the integrator's answers
  `flightdeck landing resolved|blame|file|not-ours`

## Supersedes

- L3 swarm spec §2, "at most one swarm per project".
- The flywheel run-integration spec's Agent Mail identity, its reservation TTL of 3600 s, and its
  fail-closed `am` guard.
- The flywheel intake spec §10, delivery as `am mail`.
- The audit's one-swarm-per-project model. Its reconciler, leases and honest states are kept, keyed
  per intake.
- `docs/FOLLOWUPS.md`'s 2026-12-04 interim fix (call `staffRelease` from the refresh). The
  reconciler replaces it.

## Left to the builder

- The exact lease thresholds within the ranges in §4, and the reconciler's period (15–30 s).
- Whether the landing merge is a fast forward of M or a `--no-ff` merge. Follow the repository's
  existing history style.
- How the worktree recipe is pre-filled from earlier build failures.
- The footprint field's shape in the plan schema, and how planning is prompted to fill it.
- Whether the lock table and reconciler live in the app or in hostd. Either is fine, as long as the
  guard and CLI reach them over the control socket with a timeout.
- Codex edit watching under each approval policy, and whether Grok and Gemini report edits. Where
  they can't be stopped before an edit, they get detection and the guard.
- Phasing. A suggested order, each step useful on its own:
  1. per-intake swarms, the reconciler and honest states;
  2. the lock table, leases, the guard and identity, with `am` removed;
  3. lanes, worktrees and the integrator;
  4. footprints, forecasts and the coordinator.

## How we'll know it works

- **The 2026-12-06 stranding is replayed in a test project.** Intake A waits on a gate, then intake B
  is released. A shows "Waiting on gate". When the gate closes, A's swarm claims within one
  reconciler tick, while B keeps running on its branch lane.
- **Two intakes run in a scratch repository.** B's lane lands wave 1 on a main checkout that has
  uncommitted, non-overlapping edits from A's agents, and those edits survive. A landing that
  touches an A-held file waits until A commits.
- **A forced merge conflict** between A's and B's waves is resolved by the integrator, and the gate
  passes. A forced red gate reopens the right task in B, with the failure output.
- **The coordinator holds before the collision.** Given two tasks in different intakes with
  overlapping footprints on one interface file, it holds or orders before either is claimed. The
  card shows the action, and Undo reverts it.
- **Leases.** Killing an agent's process releases its locks within the grace period, and the task
  is reclaimed. A closed task holds no locks.
- **No `am`.** With `am` off the PATH and its hooks uninstalled, a full swarm run passes:
  identity, locks, guard, contested, delivery and hand-off. `rg -n '"am"|am macros|file_reservations'
  Sources` returns nothing.
- **No bypass text.** The guard refuses a Flight Control agent's commit on a path another agent holds,
  and the message contains no bypass instructions. A hand-run tab's commit on that path is allowed
  and logged.
- **Unstaffed shows.** A deliberately refused staffing shows Unstaffed with attention within 5
  minutes, and never Executing.
- **Waiting for code to arrive.** A lane task ordered after a main-lane task is not claimed until
  that task's closing commit is in the lane's HEAD, and the card says why. A lane agent's `br close`
  shows in the main checkout's store at once, and no landing changes main's `.beads`.
- **Main already red.** With main's tip already failing one test, a lane landing that adds no new
  failure lands. The failure is filed in the main-lane intake, and no lane task is reopened for it.

## Calls I made (please check)

1. **Agents in one swarm share that swarm's checkout,** with Flight Deck locks. There is no worktree
   per agent. This keeps the 2026-11-25 "not all-in on worktrees" direction inside each lane.
2. **The integrator and coordinator are agent tabs driven by Flight Deck code.** Queue, gate,
   forecasts and the final update of main are code. Agents get conflict resolution, failure triage
   and semantic judgment.
3. **A branch lane holds new claims while its wave lands.** The alternative, landing in the
   background while the next wave runs, makes the back-merge collide with uncommitted work in the
   lane.
4. **Landing updates main inside the main checkout,** under a landing lock, with `--ff-only`, after
   gating in a separate integration worktree. Git cannot check out main in a second worktree.
5. **Cross-lane overlap goes to the coordinator, not the lock table.** Two lanes editing one file is
   a merge risk, not an edit clash. Same-lane overlap is handled by code with no agent.
6. **A shared infrastructure stack is a lock on a `stack:` resource token** by default, so lanes
   take turns rather than corrupting each other.
7. **The coordinator may not hold work that would idle a lane** for more than 10 minutes without the
   maintainer. This is the guard against serializing the project.
8. **A prerequisite two intakes share goes to the intake that released first.**
9. **Hand-run tabs use the bypass and `flightdeck lock`.** There is no import of `am` reservations
   at cutover.
10. **Lanes share the main checkout's task store,** and no lane's `.beads` ever reaches main. The
    alternative, a store per worktree, splits task state and conflicts on every landing.
11. **A prerequisite counts as met only when its code is in the waiting task's checkout.** A
    background back-merge keeps that wait short. The alternative, mid-wave back-merges into lanes
    with uncommitted work, risks clobbering that work.
12. **The gate judges a landing that failed twice against a baseline of main's own tip,** and reports a red main to the
    main-lane intake. Main-lane commits stay ungated, as decision 3 requires.
13. **Removing `am` is a one-time migration of every Flight Control project** at the first launch of
    the shipping build, not a per-project switch. It avoids maintaining both code paths.
