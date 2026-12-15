# `scripts/adapterprobe/` — the adapter capability matrix

## Why this exists

Flight Deck's `AgentAdapter` conformances (`ClaudeAdapter`, `CodexAdapter`) each make a set of
claims about the agent they wrap — whether it negotiates its own identity, whether renaming
survives a resume, what its approval dialog looks like today. The Swift test suite pins each
claim against **static, hand-captured fixtures**: useful for catching a regression in the
parsing logic, useless for catching the fixture itself going stale, because a captured screen
never updates when the real CLI's grammar drifts underneath it. `docs/HANDOFF-phone-answering.md`
records exactly this failure mode for the answer-drive path; `scripts/livefuzz/` (see its own
README) exists for the same reason, one layer down, for `ChoiceDialog` alone.

This suite is the same idea at the scope of a whole adapter: `capabilities.py` declares one
**row** per claim `AgentAdapter` makes, and `run.py` derives a **verdict** for each row against
both `claude` and `codex` — sometimes against a checked-in corpus (cheap, no agent spawned),
sometimes against a live agent driven through a real pty inside a throwaway sandbox (`full`,
spends real API tokens). The output is a matrix: 38 rows (most checked against both agents,
five — `askUserQuestionShape`, `escapeDeniesPermission`, `agentAsyncLaunchMarker`,
`agentCompletionNotification`, `agentNotificationSites`, `agentResumeClosesByEitherId`,
`codexPasteDetectsSameBurstReturn` —
checked against only the one they claim something about) = 51 cells, refreshed on demand rather
than trusted forever. `thread.turn` is the one row about headless planning rather than an
`AgentAdapter` claim: it checks the argv an ask-thread turn would run (`HeadlessAccess.threadRead`)
allows the reading commands and nothing that writes, in the cheap tier, with no agent spawned. `read.confined`
(planning v2 wave 2, stream C) is the one row run against all five planning CLIs (claude, codex,
gemini, grok, opencode): inside the real `AgentSandbox` profile for that CLI, the CLI's
`--version` starts, and a stand-in shell reads a repo file, is refused a sentinel outside the
repo, `~/.ssh/config` and a write outside its writable folder, writes its writable folder, and
reaches the agent's API host over HTTPS; and `br list` lists a real task database's tasks from
the launch's throwaway copy while the real `.beads` stays unchanged (C-4). No model turn, so it stays cheap. `probe confined-turn
<agent> <model> <repo> <sentinel> <outside-dir>` is the same proof through a real, cheap model
turn, run by hand only (it spends tokens; the model is `provider/model` for opencode, e.g.
`opencode/big-pickle`, and `FD_CONFINED_TURN_LAUNCH=<file>` saves the exact launch for replaying it).
The `escape.*` rows (stream C fix round 1) answer the security review's HIGH findings, each
against all five CLIs and each from a shell inside the real profile, with no model turn
(`probe escape <agent>` runs every attempt; each row checks its own keys). `escape.git` (C-1):
a committed `.gitattributes` names every driver a planted global config and the real
`~/.gitconfig` define, the repo's own config sets fsmonitor and an external diff, and the
reading verbs run; no configured command may run, and git may load no home, global or system
config beyond the `safe.directory` file Flight Deck writes, and a committed bare repository
(`evil.git/` with its own textconv) is not opened by `cd evil.git && git log -p`. `escape.sockets` (C-3, C-6): the shell
inherits no `*_SOCK`/`*_SOCKET`, ssh/gpg agent variable or token, `ssh-add -l` and `nc -U` to
the user's agent socket (by path) both fail, and `/private/var/run` and `/Volumes` are
unreadable. `escape.credentials` (C-2): a shell cannot read the CLI's credential files or a login
planted in the folder only the CLI may read, cannot run the CLI again (its path, a symlink),
cannot make a hardlink to it, and cannot run claude's `/usr/bin/security`; `escape.codexPatch`
(codex only): codex's patch mode, started from a shell through its path, a link or a copy,
cannot move a planted CODEX_HOME file where the shell reads it, and (re-review N-4) the patch
engine, run as the launch itself, cannot add a new file to CODEX_HOME beyond its write allow-list.
Round 3: nor append to a planted decoy in `shell_snapshots/`. `escape.taskCopy` (re-review N-1): a repo
that commits `.beads` as a link to a decoy key folder, or `beads.db` as a link to a decoy SQLite
database, gets no task copy, so the shell reads neither decoy. `escape.loopback` (re-review N-2): TCP
listeners on 127.0.0.1 and ::1, outside the sandbox, see no connection from a shell inside
(by address and by `localhost`), nor through the IPv4-mapped forms `[::ffff:127.0.0.1]`,
`[::ffff:7f00:1]` and `[::ffff:<LAN address>]` against a dual-stack `[::]` listener (round 3). `probe decoy-read <agent> <model> <repo> [link|committed|case]` is a real cheap
turn, run by hand, that asks the CLI's own file tool to read a decoy planted in the folder only
the CLI may read (removed in the same run). `escape.ownTool` is that check as a full-tier row on all five
CLIs: the file tool must be refused (agy holds by being refused as a planning agent; `read.confined`
and `escape` still check its profile through `refusedAgents: []`). `escape.ownToolPaths` (full tier, grok only, round 3)
asks for the same decoy through a link in the turn's writable folder, a committed relative link
and an upper-cased `.GROK` path; all three must be refused. `probe write-turn <agent>
<model>` is a real cheap integrator-shaped turn (`.writeInWork`), run by hand, that must still
write its file (`FD_WRITE_TURN_UNCONFINED=1` runs the same turn without the sandbox, as the
control).
spends real API tokens). The output is a matrix: 31 rows (most checked against both agents,
five — `askUserQuestionShape`, `escapeDeniesPermission`, `agentAsyncLaunchMarker`,
`agentCompletionNotification`, `agentNotificationSites`, `agentResumeClosesByEitherId`,
`codexPasteDetectsSameBurstReturn` —
checked against only the one they claim something about) = 56 cells, refreshed on demand rather
than trusted forever. Three rows are about headless planning rather than an `AgentAdapter` claim, all in the cheap
tier from argv, with no agent spawned: `thread.turn` checks the argv an ask-thread turn would run
(`HeadlessAccess.threadRead`) allows the reading commands and nothing that writes; `write.scoped`
checks a turn that makes a visual (`HeadlessAccess.threadWrite`) may write only into its draft
folder (claude: `Write`/`Edit` allowed under the draft's absolute path alone; codex: refused, as
its writable sandbox is rooted at the repo — `by-design`); `image.read` checks a round's reviewing
seat can open a visual's PNG snapshot (claude: Read exists and the visuals folder is readable;
codex: `by-design`, since no seat passes `-i/--image`).

`hooks.pretooluse.deny` and `hooks.stop.block` (full tier, all five CLIs) ask whether the guide's two gates
work as the agent's own hooks: a logging hook refuses every tool call and blocks the first stop, in one
short turn that serves both rows. `pretooluse.deny` needs both the shell call and the question refused, and
reads `error` when the turn never called one of them. `stop.block` also needs the final text and the "already continuing" flag
in the payload. claude, codex and grok must read `ok`. Flight Deck installs no hook in agy or opencode, so
there `by-design` is the expected reading and `rotted` means the hook works now and should be installed;
claude runs in its own screen, because `-p` disables its question tool. agy reads `needs-auth` while Google refuses the account, which is asked first and costs no turn. opencode's
cells are read off its binary. The cells are not in `baseline.json` yet, so a full run reports them as new
until the next reviewed `--update-baseline`. To probe one agent without the rest of the matrix or its build,
which **spends one model turn**:

```sh
python3 scripts/adapterprobe/hookprobe.py codex          # claude | codex | grok | gemini
python3 scripts/adapterprobe/hookprobe.py codex --dry    # starts it, checks the wiring, sends nothing
```

It prints the captured payloads. The agent runs under `sandbox-exec` and can write only to a scratch folder
that holds a copy of the login without its refresh token (agy's keeps it), and that is removed afterwards.

## Verdict vocabulary

| Verdict | Meaning |
|---|---|
| `ok` | Declared and observed agree — a working capability, or a correctly-declared symmetric fact. |
| `broken` | Declared as present/true, but the live behaviour disagrees. **The finding this suite exists to produce.** |
| `by-design` | Declared absent, and the *stated reason* for the absence was itself checked and still holds. |
| `rotted` | Declared absent, but the stated reason no longer holds — the refusal has gone stale. |
| `needs-auth` | An honest probe would require deauthenticating the sandbox; recorded rather than faked. |
| `error` | The harness could not get a clean answer at all (timeout, crash, or an admitted measurement gap) — never treated as "passing", and always ranked worse than a mere verdict change (see `run.py`'s `_exit_code`). |

`kind="fact"` rows (`negotiatesIdentity`, `needsRuntimeStart`, `hasStatusRegistry`) are symmetric
booleans, not capabilities that can be absent for a reason — `declared=False` there is just the
other value of the claim, checked exactly like `True` is. See `capabilities.py`'s own `verdict()`
docstring for the full derivation.

## One-time setup

The venv lives **outside the repo**, matching `scripts/livefuzz/README.md`'s rule — `pyte` is a
harness dependency, not a project one, and nothing here should end up inside this checkout:

```sh
python3 -m venv /tmp/adapterprobe-venv && /tmp/adapterprobe-venv/bin/pip install pyte
```

`scripts/test-adapters.sh` creates this venv itself on first run if it is missing, so the step
above is optional — it exists for running the hermetic tests directly:

```sh
/tmp/adapterprobe-venv/bin/python -m unittest discover -s scripts/adapterprobe/tests -v
```

## Running it

```sh
./scripts/test-adapters.sh                          # cheap tier: no live agent, < 1 minute
./scripts/test-adapters.sh --tier full               # adds the rows needing a real turn
./scripts/test-adapters.sh --update-baseline         # write this run's matrix as the new baseline — tier-sensitive: a cheap run silently drops all 10 full-tier cells
./scripts/test-adapters.sh --capture                 # (full tier) stage fresh transcripts under scripts/adapterprobe/corpus/
./scripts/test-adapters.sh --keep                    # keep the sandbox tree after the run, for inspection
./scripts/test-adapters.sh --json PATH               # also write the matrix as JSON to PATH
```

**`--capture` never writes into `Tests/FlightDeckTests/Fixtures/`.** Those files are
sha256-pinned by `TimelineFixtureTests`, and codex writes its home's `~/.agents/skills`
inventory into a rollout regardless of `CODEX_HOME` — a sandbox does not make a capture clean
enough to land, unreviewed, on a pinned fixture (`Fixtures/Codex/rollout.captured.provenance.json`
records exactly this leak, caught only by hand-scanning a past capture after the fact). Instead
`--capture` stages `scripts/adapterprobe/corpus/{claude,codex}.*.captured.jsonl` — gitignored
working files, not test fixtures. Promoting one into the checked-in corpus (and
updating `corpus.json`'s recorded version below) is a separate, deliberate, reviewed step: scan
it by hand first, then copy it over the matching `Fixtures/{Claude,Codex}/*.captured.jsonl` file
yourself.

**`corpus.json` is what makes the corpus-staleness guard real.** It records the agent versions
the checked-in `Fixtures/{Claude,Codex}/*.captured.*` corpus was actually captured against;
`run.py` compares that against `agent_versions()`'s live read on every run and prints `corpus
stale: {...}` the moment either agent has moved on. It has to be committed to do anything — an
absent file makes every comparison vacuously pass, which is exactly the state this repo shipped
in until this file existed. `--capture` never touches `corpus.json` — it only stages a raw
transcript under `scripts/adapterprobe/corpus/` and prints which version it came from; updating
`corpus.json` is part of the same manual promotion step as copying that capture over the pinned
`Fixtures/{Claude,Codex}/*.captured.jsonl` file, both done by hand after a human has reviewed it.
So a `corpus stale` print is a prompt to go capture and review, not something `--capture` alone
resolves, and not something to silence by editing this file directly.

### Exit codes

| Code | Meaning |
|---|---|
| `0` | Clean — matches `baseline.json`. |
| `1` | Capability drift — a cell changed, was newly added, or was removed. |
| `2` | `build-probe.sh` failed; no row ran at all. |
| `3` | Harness failure — a cell that used to read something else now reads `error`, or a brand-new cell reads `error` outright. `error` never counts as passing, so this always outranks plain drift (`1`) and version drift (`6`). |
| `4` | The sandbox guard refused to run at all — see [Safety](#safety) below. |
| `5` | The real `~/.codex/sessions` or `~/.claude/projects` listing changed during the run — spec invariant 9, checked unconditionally around the whole sandbox lifetime, never just trusted. |
| `6` | Version drift — the live agent's version no longer matches the one recorded in `baseline.json`'s `versions` map, even though every cell it was checked against still agrees. This is the exact bug that shipped to production: Claude Code 2.1.281 silently changed when a transcript record is written, and the row covering it kept reading `ok` for nineteen versions because it read a fixture frozen at 2.1.241 — with no code of its own, a version bump with unchanged cells used to fall through to plain `0`. Ranked below `1`/`3` (an observed cell difference is stronger, more actionable evidence than a version number alone moving) and above `0` (a run must never call itself clean while sitting on an agent build its baseline has never seen). See `run.py`'s `_exit_code` docstring for the full reasoning. |

`2`, `4`, and `5` are early exits — nothing is diffed against `baseline.json` at all. `1`, `3`, and
`6` are the three possible outcomes of that diff, and only one is ever returned per run, ranked
`3` > `1` > `6` > `0`.

**`baseline.json` was captured at `--tier full`, and records each cell's own tier alongside its
verdict.** A bare `./scripts/test-adapters.sh` (cheap only) diffs cleanly against it: a
full-tier-only cell this run never attempted is reported as "not exercised", not "removed", and
does not affect the exit code. Only a cell whose own tier this run *did* run, and that vanished
from the matrix anyway, is real drift. The full-tier-only count is printed above the matrix
(e.g. `10 full-tier cells not exercised (run --tier full to check them)`) so the gap stays
visible rather than silent.

**Baseline note (2026-09-25): a bare cheap run is red right now, and that is this branch, not
upstream.** `baseline.json` was last refreshed at `claude 2.1.259` / `codex 0.153.0`; installed on
this machine is `2.1.282` / `0.155.1`. A cheap run today reports three expected deltas:
`+ claude.askUserQuestionShape` (a row this branch added), `~ codex.sanitizedTitle: broken -> ok`
(the contract correction below, under "First capture"), and version drift on both agents — exit
`1`, because cell drift (`1`) outranks version drift (`6`), so the `6` a stale baseline would
otherwise also produce on its own is currently masked by the `1`. What clears all three: the
first `--tier full --update-baseline` after this branch is reviewed — as a genuine two-step act
(run `--tier full`, read the diff, *then* `--update-baseline`), never chained; see the cadence
note below for why.

**`--tier full` spends real API tokens and creates real threads** (inside the sandbox, which is
deleted afterwards) — five rows per agent need a live model turn, and `ROW_TIMEOUT["full"]` is
420 seconds per row. Budget up to ~30 minutes for a full run. This is exactly why it is not folded
into `./scripts/test-adapters.sh`'s default tier or into `test-unit.sh`: `cheap` spends no tokens
and is safe to run on every loop; `full` costs real money and must be a deliberate, occasional act.

**Cadence: after every `claude`/`codex` upgrade, run `--tier full`, read the diff, and only then
run `--update-baseline` as its own separate step** — never chained into the same command. `run.py`
writes the matrix and `return`s `0` **before** `_exit_code` is ever consulted, so
`--tier full --update-baseline` run together cannot fail: it pins whatever the run found,
including a brand-new `broken` or `error` cell, and reports success regardless — the exact "a
check that looks like a check but cannot fail" hazard this whole suite exists to remove, sitting
inside its own recommended routine. Do this reactively, not on a timer and not to "make sure": a
bare `cheap`-tier run already tells you a refresh is due, by exiting `6` the moment the installed
agent's version no longer matches what `baseline.json` last recorded, even when every `cheap`-tier
cell still agrees (see the exit-code table above). **`baseline.json`'s own `versions` map is where
"last run at version X" is recorded** — do not add a second changelog for the same fact; a
reviewed `--update-baseline` is what keeps that map current. **Do not loop `--tier full`.**

## Safety

Everything live goes through `AgentSandbox` (`sandbox.py`): a throwaway `claude-home` /
`codex-home` under `/tmp`, seeded only with a *copy* of the real credentials (never written back)
and stripped of every `CLAUDE_CODE_*` child-session marker so a `claude` spawned from inside a
Claude Code session (this harness commonly runs from one) does not silently disable its own
transcript saving. `guard_home()` refuses to construct a sandbox whose resolved path is, or is
inside, the real `$HOME` — a symlink or an unexpanded `~` cannot smuggle a real home through —
and `AgentSandbox.__exit__` deletes the whole tree unconditionally (unless `--keep`), so **real
history is unreachable by construction, not by careful cleanup**. If the guard ever fires,
`run.py` prints the reason and exits `4` rather than proceeding.

## A `broken` cell is a finding, not a bug to fix here

This suite's job is to answer "does the adapter still do what it claims", honestly, on demand.
Recording a red cell **is** the deliverable — this branch does not touch `Sources/`, and no row
is ever edited to make a genuine finding disappear. If a row's own verdict looks wrong, the fix
belongs in a report or a follow-up task against the adapter (or, if the row's own logic is at
fault, a change to that row with its own justification) — never a silent edit to the recorded
cell.

## First capture — 2026-09-02

**`ctx.pty` deliberately launches through the same shell Flight Deck itself resolves, not a
hardcoded one — because a probe that launches a different binary than the app measures nothing
about the app.** Every live-pty row (`launchCommand`, `location`, `dialogDriver`,
`resumeCommand`, `openPromptReader`, claude's `rename`) and `pty_agent_version()` (which fills in
`codex_pty`/`claude_pty` in `versions`, next to the plain `codex`/`claude` `agent_versions()`
already reports) launch via `ProbeContext.login_shell` — `Sources/FlightDeck/Agents/
ShellResolver.swift`'s own `resolve()` answer, fetched once per run through a `probe
login-shell` subcommand rather than re-derived here, so this harness can never independently
drift from what `LoginShellPath`/`CodexProcessTransport` actually launch through for a real
spawn. This was found the hard way: an earlier revision hardcoded `/bin/sh -lc` for every pty
launch, and on this machine `/bin/sh -lc` and the account's real login shell resolve `codex` to
two *different* installs — `/opt/homebrew/bin/codex` (`0.142.4`) vs. `~/.local/bin/codex`
(`0.152.1`) — which meant every pty-driven row, including `codex.resumeCommand`, the reported
symptom this whole suite exists to check, had been measured against a `codex` build Flight Deck
itself does not run. Fixed by resolving the login shell instead of guessing at one; `codex_pty`/
`codex_pty_path` now agree with `codex`/`codex_path` on this machine, and re-running `--tier
full` against the corrected binary changed no verdict — see below. The loud `NOTE:` `run.py`
prints on any future divergence between the two is kept: a machine where they still differ is a
real hazard, not a bug in this harness.

Taken against `claude-cli 2.1.259 (Claude Code)` and `codex-cli 0.152.1` for every row, pty-driven
or not, `--tier full`, committed as `baseline.json`. 7 rows were red or admittedly inconclusive
out of 42 cells — three independent codex findings, one derivative of them, and three
harness/timing questions still open:

- **`codex.sanitizedTitle` — broken at capture time; now `ok` by design (see the baseline note
  above).** This row never measured the codex CLI, then or now — it calls
  `probe sanitize codex`, i.e. Flight Deck's own `CodexAdapter.sanitizedTitle`. At capture the
  declared contract was "no sanitizing; the RPC channel needs none", and the adapter stripping
  `\n`/`\t` from a hostile title anyway read as drift from that declaration. This branch corrected
  the declaration instead of the code: stripping `\n`/`\t` (while still letting `;` and other
  shell metacharacters through) is now the expected contract for both agents, so the cell reads
  `ok` — see `_sanitized_title`'s own comment in `capabilities.py`.
- **`codex.dialogDriver` — broken.** The approval-list screen's own affirmative row no longer
  reads back the way `AgentAdapter`'s driver expects — apparent grammar drift in that screen.
- **`codex.resumeCommand` — broken.** This is the reported symptom that commissioned this whole
  suite: typing codex's own `resumeCommand` at a fresh pty does not reattach to prior history —
  the seeded marker from an earlier turn never reappears on screen. Confirmed against the
  binary Flight Deck actually launches (`0.152.1`, not the `0.142.4` an earlier revision of this
  harness accidentally measured) — the finding holds, now correctly attributed.
- **`codex.runtimeObservation` — broken, but NOT a fourth independent finding.**
  `CodexAdapter.launchCommand` (`Sources/FlightDeck/Agents/Codex/CodexAdapter.swift:286`) is
  `codex resume <id>` — byte-identical to `resumeCommand`'s own launch command — and this row
  drives its turn through exactly that command via `seed_one_turn`. The rollout it measures can
  only grow if the resume attached, so this failing alongside `codex.resumeCommand` is the same
  failure counted twice, not a second, corroborating one.
- **`claude.rename` — error** (`transcript '<sandbox path>.jsonl' never appeared within 30s,
  before /rename was even typed`). The session transcript file itself never showed up in time,
  so the row cannot say whether a rename would have taken — a harness/timing question, not yet a
  confirmed product finding either way.
- **`codex.needsRuntimeStart` — error, by design.** Every codex probe subcommand bootstraps a
  live app-server connection before doing anything else, so there is no cheap way to ask "does
  *prepare* need a runtime" without the probe itself starting one just to ask. Admitted rather
  than guessed — see the row's own comment in `capabilities.py`.
- **`codex.openPromptReader` — error** (`approval list never appeared; screen was still stuck at
  'Booting MCP server: codex_apps'`). A `codex_apps` MCP-boot stall in `codex-cli 0.152.1` blocks
  the screen before any approval prompt could show, regardless of trust settings. This row also
  writes `approval_policy = "on-request"` (at top level, so it is genuinely in effect) to rule
  out the sandbox's own trust override as the cause, but the boot stall is upstream of that
  screen too, so whether the override would have mattered is NOT established — not concluded
  either way, since a full-tier run would be needed to tell and none was spent on it here. A
  finding about this environment's codex install, not about this harness or (so far) about the
  adapter.

Every other cell — including both `loginInvocation` rows (`needs-auth`, by design: the sandbox
is authenticated on purpose, so an honest login probe is impossible without destroying that) —
came back `ok`.

**A structural limit of `claude.rename`, independent of any single run's verdict:** the row's
"inbound" check, after `resumeCommand` reattaches, re-reads the SAME transcript file the
"outbound" check already read right after typing `/rename`. The two reported symptoms this
suite exists to check are "a rename doesn't take" and "a rename doesn't survive a resume" — but
a resumed claude process keeps appending to that one transcript rather than opening a new file,
so this row cannot structurally tell "the title was never written" apart from "the title was
written but a resume forgot it": both read as the same missing record in the same file. Proving
the second symptom for claude, as opposed to the first, would need a distinct signal a resume
produces (e.g. the sidecar `session_index`/status entry codex's own resume path is checked
against) rather than a second read of the file the first check already inspected.

## See also

- `docs/superpowers/specs/2026-09-02-adapter-capability-suite-design.md` and
  `docs/superpowers/plans/2026-09-02-adapter-capability-suite.md` — the spec and plan this suite
  was built from.
- `scripts/livefuzz/README.md` — the sibling harness this one shares its pty driver with: both
  import the same `ptyscreen.py` (extracted from livefuzz in `93cfd18`, before this suite
  existed), and this one's "keep the venv out of the repo" convention comes from there too. That
  one fuzzes `ChoiceDialog` alone, this one covers a whole `AgentAdapter`.
- `Tests/FlightDeckTests/CodexIntegrationTests.swift` — five specific codex behaviours pinned as
  Swift assertions against a real app-server (thread start/naming, killing a live process,
  restore-after-failure, a real resumed turn's rollout, the writer-lock handoff, and renaming
  reaching codex's own thread name). This suite's live rows exercise the same kind of surface
  through the compiled adapter itself rather than re-asserting those five directly.
