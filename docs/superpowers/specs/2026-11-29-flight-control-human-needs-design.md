# Flight Control: human needs, surfaced in planning

Status: design, awaiting approval. Date: 2026-11-29.

## Why

On 2026-11-12 the fieldapp swarm stalled at 5/5 with every agent blocked. Each one stopped
on a `BLOCKED:` line for something only the maintainer could supply:

| Task | What it needed |
|---|---|
| fieldapp-fdq | a human security review sign-off |
| fieldapp-srs | access to the deployed API (Auth0 token, Northflank, or GHCR `read:packages`) |
| fieldapp-1r1 | the Anthropic request sent; an OpenAI API key and a Codex access token |
| fieldapp-lg6 | an Anthropic or OpenAI test API key |
| fieldapp-pi4 | running m7i.xlarge and m7g.xlarge hosts in us-east-1 |

Each of these needs was already written down in the plan: in the owner line ("Owner: security
lead"), in labels (`external-dependency`, `spike`), and in the acceptance criteria ("a prototype
call with a test API key", "security review signs off", "both instance families"). Nothing
read them. Planning has no place to record a need, `br ready` treats a task as ready once its
dependencies close, and a blocked agent keeps its slot and its claim. Today the only way to
find a need is for an agent to hit it mid-run.

## Intent

Every human requirement in an intake should be visible while it is being planned, and should
stay visible as a live queue next to the tasks until it is met. A task that depends on an
unmet need is never dispatched. All other work keeps flowing.

## Decisions the maintainer made

1. **Where needs appear:** they are raised in the planning rounds, then carried through as a live
   queue next to the tasks, in a tab beside Notes in the intake's right-hand inspector.
2. **How strict:** an unmet need blocks only the tasks that depend on it. Those tasks are never
   dispatched. The rest of the swarm runs.
3. **How needs are found:** the planner declares them, and a reviewer cross-checks the task
   text for needs it implies but nobody declared.
4. **Who resolves them:** the maintainer alone. One queue is enough, with no routing to other
   people.
5. **Where they are stored:** as beads ("need beads") that block their tasks. Beads is the
   record, and Flight Deck reads and displays them.
6. **What "met" means:** if a need declares a probe, Flight Deck runs it when the maintainer
   marks the need met, and unblocks the tasks only if it passes. If there is no probe, the
   maintainer's click is enough.
7. **Mid-run `BLOCKED:`:** when the block is an outside input, the agent's reason becomes a new
   need, the task is set to depend on it, and the slot goes to the next ready task. A quick
   question to the maintainer is not a need. It stays on today's blocker card, and the agent
   waits with its context intact.
8. **Shared needs:** a need is one item that lists every task it blocks, so it is resolved once.
   The planner and reviewer merge duplicates.

## Goals

- If the 2026-11-06 fieldapp intake were re-planned, all five needs above would appear in the
  Needs queue before release, and none of the five tasks would be claimed while its need was
  unmet.
- A blocked agent never holds a swarm slot.
- Needs survive restarts and stay visible outside Flight Deck, because they are beads.

## Non-goals

- Flight Deck does not become a secrets manager. It checks that a credential is present. It does
  not store, inject or rotate credentials.
- No routing of needs to other people, and no notifications beyond what Flight Deck already shows.
- No migration of existing blocked beads. The fieldapp backlog is fixed by hand.
- Needs are not scheduled or ordered. The ETA design (2026-11-19) can treat a task that a need
  blocks as blocked, and nothing more.

## Anti-goals (failure even if it technically works)

- **A noisy queue.** If the reviewer invents needs for things an agent could do itself, the
  maintainer stops reading the queue. Every inferred need must quote the task text that implies
  it.
- **Probes the maintainer didn't approve.** A probe is a command written by a model, so it must
  never run without the maintainer seeing it and clicking. Nothing runs on a timer.
- **Hidden blocks.** No need may stop work without the maintainer being able to see which tasks
  it holds and why.

## Constraints and facts the design relies on

- **A deferred bead hides from ready and still blocks.** This was verified 2026-11-29 with `br`
  in a scratch repo: a bead created `--status deferred` does not appear in `br ready`, its
  dependents are not ready, and `br close` on it makes them ready. Need beads therefore cannot be
  claimed by the swarm or by any agent running `br ready` by hand, and they need no special
  filter.
- **The task shape has no needs field.** `NewBead` (`Sources/IntakeKit/ChangeSet.swift:86`) has
  title, type, priority, description, acceptance, labels, taskKind, refs and estimate. It has no
  owner and no deps field. Dependencies are `ChangeOp.addEdge`.
- **Release is a pipeline.** It runs `IntakeService.swift:2860-2893`: the export commit, then
  `ApplyPlanner.plan`, then `encodeRouting`, then `BeadWriter.apply`, which runs `br create` and
  `br dep add`.
- **Planner output uses strict JSON schemas.** They are in `RoundSchemas`
  (`Sources/IntakeKit/RoundPrompts.swift:131`). Polish, fresh-eyes and dedup rounds return
  a `ChangeSetPatch`.
- **Swarm today:**
  - A claim is `br update --claim` (`SwarmBackend.swift:68`). A give-back is `returnToOpen` (:77).
  - `BLOCKED:` and `fd-blocked` are parsed by `AgentOutputScan` and stored by
    `SwarmService.recordSignals` (:327).
  - A blocked agent stays `.working`. `freeSlots = cap - activeCount - pending`
    (`SwarmController.swift:55`).
- **Agent environment.** An agent's env comes from the leased account's `settings.json` `env`,
  merged in `ClaudeProfile.environment` (`ClaudeProfile.swift:84`, `ClaudeUserEnv.swift:18-31`).
  That is where a credential has to live for a swarm agent to see it.
- **The inspector after release.** The inspector modes are `notes, rounds, task`
  (`DetailLayout.swift:38`). The inspector stays available after release, and none of it reads
  swarm state yet.

## The design

### 1. A need

A need is one bead with these properties:

- **Status:** `deferred` while unmet.
- **Type:** `task`.
- **Labels:** `need` and `need:<kind>`, where kind is one of:
  - `credential`: a key, token or login an agent must have
  - `infra`: a machine, account or service that must exist
  - `access`: permission to reach an existing system
  - `approval`: a decision only the maintainer can make
  - `outbound`: a message only the maintainer may send
  - `signoff`: a human review of finished work
- **Title:** what is needed, as an imperative the maintainer can act on ("Provide an OpenAI test
  API key to swarm agents").
- **Description:** why it is needed, and how to satisfy it.
- **Need block:** a fenced `fd-need` JSON block in the description that holds:
  - `kind`
  - `source`: `declared`, `inferred` or `blocked`
  - `evidence`: the quoted text that implies the need (required for `inferred` and `blocked`)
  - `probe`: optional, see §4
  - `any_of`: optional. Use it when several different inputs would each satisfy the need, such
    as "an Anthropic or OpenAI test API key". It is a list of alternatives, each with a short
    label and its own probe, and the need is met when any one alternative passes. *(Designer's
    call.)*
- **Edges:** each task the need holds gets a `blocks` edge from it, so the need is a dependency
  of the task.

Several tasks can depend on the same need, and that is the normal case.

### 2. Planning: declare

The planner's change-set schema gains a need entry. Its shape is left to the builder: either a
`NewBead` with a `need` payload or a sibling `NewNeed` op. It has a tempId so `addEdge` can
point tasks at it. The encode prompt (`RoundPrompts.swift:675`) tells the planner:

- For every task, ask what it needs from outside the repo and the agent's own tools: a
  credential, infra, access, an approval, an outbound message or a sign-off. Declare each one as
  a need, and link the task to it.
- Reuse a need that already exists instead of declaring a duplicate.
- When only an end-to-end or sign-off criterion needs the outside input, split the task. The
  agent-doable part becomes its own task with no need. The part that needs the input depends on
  the need. *(Designer's call: the maintainer chose "block the task", and this keeps a need from
  holding back work an agent could finish. Veto it and tasks are blocked whole.)*

### 3. Planning: cross-check

A needs-audit pass runs after encode, as its own reviewer seat or folded into fresh-eyes (the
builder decides). It reads every task's title, description, acceptance criteria, labels and
owner lines, and returns a `ChangeSetPatch` that can:

- add an inferred need, with `evidence` quoting the text that implies it
- link a task to an existing need
- merge two needs that describe the same input
- remove a declared need that plainly isn't one, with a stated reason

The pass is told what counts. A need is something the agent's environment cannot provide and
the agent may not do itself: secrets it doesn't have, money-spending infra, accounts, messages
to outside parties, and human judgment. It is told that "the agent would have to read more code"
or "the agent would have to run tests" are never needs. Text patterns that should trigger a
look include owner lines naming a human role, `external-dependency` labels, "real/live/deployed
service", "test API key", "signs off" or "security review", "in writing" or "sent to", named
instance types or regions, and "Business/Enterprise" accounts.

The planner's declared needs and the audit's additions appear together. Each inferred one is
marked, so the maintainer can drop it during review like any other proposed change (through
`ReviewAmendments`).

### 4. Probes

A probe is optional. It is a machine check that the need is met. There are two forms:

- `{"env": "OPENAI_API_KEY"}`: the variable is set and non-empty in the environment a swarm
  agent of this project would get (the leased account's merged env). The value is never read
  back or shown.
- `{"command": "...", "timeout_s": 30}`: runs in the project directory with that same
  environment. Exit 0 means met. Output is shown with anything that looks like a secret
  redacted (the builder picks the redaction rule).

Needs of kind `approval`, `outbound` and `signoff` have no probe. The maintainer's click is the
evidence, and they can attach a note.

**Which environment a probe checks.** No account is leased when the maintainer clicks, so a
probe checks every account that could be leased for the tasks it blocks. That means every
account in every pool those tasks' routing blocks resolve to. Before release, when routing may
not be encoded yet, it means every account in every pool the project's swarm can use. The need
is met only if the probe passes for all of those accounts. If some fail, the result names the
failing accounts. *(Designer's call: when a probe passes on one account only, the task can be
leased to another account and block again.)*

A probe runs only when the maintainer clicks **Mark met** or **Check again**. A command probe
shows its full text next to the button before the first run.

### 5. The Needs inspector

This is a fourth inspector mode, **Needs**, next to Notes, Rounds and Task (⌥⌘4), in
`DetailLayout.InspectorMode`. It is available in every intake state, from shaping through
released:

- **While shaping:** it shows needs from the working change set (declared and inferred) and
  updates as rounds finish. Editing here is the same as editing the plan.
- **After release:** it shows the need beads read from beads, with their live status, so it is
  the same queue carried forward.

The actions below work the same in both states. Before release, **Mark met** runs the probe the
same way, after the same click and with the same command preview. It marks the need met in the
change set and does not remove it. Release then writes a met need as a bead that is already
closed, with the probe result or note as the close reason. Its edges are still written, so the
record shows what each task waited on. **Not needed** before release removes the need from the
change set through `ReviewAmendments`, like dropping any other proposed change. *(Designer's
call.)*

Each item shows:

- its kind icon and title, and whether it was declared, inferred or filed from a block
- the tasks it blocks, each one clickable into the Task inspector
- its evidence quote
- its probe (if any) and the last probe result, with the time it ran

Items are sorted by how many unclaimed tasks they hold, most first. The mode's segment shows a
count of unmet needs, so the queue is noticed without being opened.

Actions:

- **Mark met.** Runs the probe if there is one. If it passes, or there is no probe, Flight Deck
  runs `br close <need>` with the probe result or the maintainer's note as the reason. Its
  tasks become ready and the swarm picks them up on its next fill. If the probe fails, the need
  stays open and shows the output.
- **Check again.** Reruns the probe without closing the need.
- **Not needed.** Closes the need with a reason, which unblocks its tasks. Use it for a false
  block or an inferred need that was wrong.
- **Merge into…** Folds one need into another, moving its edges.
- **Add note.** Adds a bead comment that is carried into the context of the tasks it unblocks.

The intake list and the project's swarm header show "N needs waiting" when any task is held by
a need. *(Designer's call: the inspector alone can be missed when no intake is open.)*

### 6. Swarm: mid-run `BLOCKED:`

**Two kinds of block (the maintainer's decision).**

- **A question to the maintainer** keeps today's path: an `fd-blocked` form or a plain question
  goes to the blocker card, the maintainer answers through `sendBlockerReply`, and the agent
  waits with its context intact and holds its slot.
- **An outside input** (credential, infra, access, outbound or sign-off) is a need. The agent
  marks it by emitting `BLOCKED: need <kind>: <what is needed>`, or an `fd-blocked` JSON with a
  `need` object (`kind` and an optional `probe`). The task prompt (`TaskPrompt.swift`) is updated
  to describe both forms and when to use each.

Only the need form triggers the steps below. A plain `BLOCKED:` line that carries no need marker
stays a question.

**Commit first.** The task prompt tells the agent to commit the work it has finished before it
emits a need. Swarm agents share one checkout, so uncommitted edits would be left in the tree
for the other agents to see. When the controller frees the slot, it also runs `git status` and,
if the tree has uncommitted changes in files the agent touched, adds a bead comment listing
them. It does not stash, reset or commit anything itself. *(Designer's call.)*

**Timing.** A need is filed when the agent's turn ends with the need marker, not while the turn
is still running. If the agent speaks again before the turn ends, the existing `.spoke` clear
rule (`SwarmService.swift:351`) applies and nothing is filed.

When a turn ends on a need signal, the controller does four things:

1. **Files a need.** It creates a need bead with `source: blocked`, using the agent's reason as
   the evidence. It takes the kind and probe from the need marker. If an open need's probe
   matches exactly, the task is linked to that need instead.
2. **Links the task.** It runs `br dep add <task> <need>`.
3. **Gives the task back.** It runs `returnToOpen`. Since the task now depends on an open need,
   it is not ready and won't be reclaimed.
4. **Frees the slot.** The agent leaves the swarm's active set, and `activeCount` drops at once.
   The tab is kept open so its transcript can be read, and it is marked "released: blocked on
   <need>". It is never re-prompted.

When the need is later met, the task is claimed fresh by a new agent. The bead's comments carry
the blocked agent's last summary and the resolution note, so the new agent knows what was
already done and committed.

For outside inputs, this replaces today's behaviour, where a blocked agent holds its slot and
its claim until the maintainer replies. The blocker-card path stays for questions, for
non-swarm sessions and for contested-file blocks.

## Left to the builder

- The exact schema shape of a need in the change set and the patch.
- Whether the audit is a new seat or part of fresh-eyes, and which model sits in it.
- The exact need-marker syntax in `BLOCKED:` lines and `fd-blocked` JSON, within §6.
- The secret-redaction rule for probe output.
- The visual design of the Needs inspector, within the content and actions above.
- How a need bead's `fd-need` block coexists with the routing `agent-context` block. Need beads
  are never routed, so they have none.

## How we'll know it works

- **Replay.** Re-run planning on the fieldapp intake that produced fdq, srs, 1r1, lg6 and pi4.
  The Needs queue lists every need in the table at the top before release. (The audit's
  inferred needs count.) lg6's key need is a single need with Anthropic and OpenAI
  alternatives. 1r1 links to separate needs for the Anthropic request, the OpenAI key and the
  Codex token. No two needs ask for the same input.
- **Gate.** Release that plan into a scratch beads repo. `br ready` shows none of the five
  tasks and none of the need beads. Marking a need met with a passing probe makes exactly its
  tasks ready.
- **Probe.** A failing probe leaves the need open and its tasks unready.
- **Block.** A swarm agent whose turn ends on a need marker frees its slot within one fill
  cycle. Its task returns to open behind a new need, and the next ready task is claimed.
- **Question.** A swarm agent that asks a plain `BLOCKED:` question keeps its slot, and the
  maintainer's blocker-card answer reaches the same session.
- **Probe scope.** A key present on one account in a two-account pool and missing on the other
  fails the probe, and the result names the missing account.
