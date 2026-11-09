# Companion repos (`--include-repo`) and the infra `on_online` hook — design

Date: 2026-11-09. Asked for by the maintainer through Quarry's Gate Speed session. The maintainer's word (relayed by
The Plan): build it now, take the recommended option on every judgment call, note the calls.

## Why

Quarry's testq ships jobs with `flightdeck run --on HOST`. A job also needs a **sibling repo**,
`/Users/me/Projects/Quarry/jsengine` (next to the `quarry` checkout; its local master has unpushed
commits, so the host cannot fetch it). `server/mix.exs` reads it at `../../jsengine` from `server/`,
i.e. the quarry repo's sibling (`JSENGINE_PATH` overrides). Today testq copies jsengine into an
ignored directory inside the tree before every run. And a cloud machine from `flightdeck infra up`
has no hook for the controller to run a step the moment it comes online, so jsengine's native
libraries get built by the first test job (~2 min) rather than in advance.

## Part 1 — companion repos

### Shape

- CLI: `flightdeck run|up --include-repo <path>[:<dest>]`, repeatable. `path` is relative to the
  CLI's cwd (absolute allowed) and names any directory inside a git repo; the repo's top level is
  what ships. `exec` refuses it (`exec` syncs nothing). `flightdeck sync <service>` re-ships the
  companions its service was started with (stored on the run record), as it re-ships `include`.
- `delegate.toml`: `include_repos = ["../jsengine", "../x:vendor/x"]` at top level (every run of
  the repo) and in `[recipe.<name>]`. Paths there are relative to the **worktree root**, not cwd.
  Merge order: top level, recipe, CLI; the same dest twice with different repos is an error
  (`include_repo_conflict`); the same repo+dest twice is deduped.
- `dest` is relative to the host checkout's root, `/`-separated. **Default `../<basename of the
  repo's top level>`** — the checkout's sibling, matching the local layout.
  (Call: the sibling default, because that is what the local layout is and what mix.exs reads.)

### What ships, and how

Each companion is synced **exactly as the main tree is**: `Snapshotter.snapshot(worktree:
<companion top>, host:, include: [])` (tracked + untracked-not-ignored, its own `.gitignore`, its
own submodule pins and checks, LFS refused), then the same `sync.tips` / `sync.push` pair into the
host's store for **that repo's own root commit**, keyed by that repo's own `wtKey`. So a repeat run
sends only what the host lacks, and two quarry worktrees naming the same jsengine share one store.
The companion's snapshot refs live in the companion repo's `refs/flightdeck/snapshots/<host>/`,
as the main tree's do.

The main `SnapshotRef` gains `companions: [CompanionPin]`, `CompanionPin = { dest: String, ref:
SnapshotRef }`, encoded only when non-empty and decoded with `decodeIfPresent` (the submodules
rule: a companion-free snapshot is byte-identical on the wire to today's). The companions travel
inside the ref, so `run.start`, `service.sync` and `reapply` carry them with no new op.

### On the host

Placement mirrors submodules: after the main tree is applied and verified and its submodules
placed (outside the main store's lock), each companion is materialized **per pool slot** as a `git
worktree` of its own store at `<checkout>/<dest>` — `checkout --force --detach`, `clean -fd` with
the companion snapshot's own excludes (never `-x`, so its ignored build output survives and builds
stay incremental), its submodules placed, its tree verified (`tree_mismatch` names the companion).
The same recover-by-rebuild rule as the main checkout applies under an exclusive lease. Before a
`worktree add` into a companion store, `git worktree prune` there (a gc'd slot leaves a stale
entry).

(Call: per-slot placement, not a shared companion pool behind a symlink. A shared pool would
need a second lease per run and can serialize runs on a different companion commit; per-slot has
neither and matches submodules. The NIF build output rustler writes lands in the main checkout's
`_build` anyway, so a shared companion checkout would not have saved that build.)

`dest` rules, checked on the controller (`invalid_include_repo`) and again on the host (never
trust the wire): relative, no empty / `.` components after normalising, at most one leading `..`,
and it must resolve inside the slot directory `checkouts/<wt-key>-<slot>/`; not the checkout root
itself, not inside `.git`, not the slot's `.fd-last-used`, not the main worktree's own name, and no
two companions nested in each other.

- A dest **outside** the tree (the sibling default) lives in the slot directory beside the main
  worktree. `Workspace.worktreeNames(in:)` and every slot rediscovery (`existingCheckout`, `usage`,
  gc) must not mistake it for the main worktree: tell them apart by whose store the `.git` file's
  `gitdir:` points into (the slot's own repo store), not by name.
- A dest **inside** the tree is written as `/<dest>/` into the slot's `flightdeck-excludes`
  **before** the main `clean -fd` runs, so the main clean, the result commit's `add -A` and the
  end-of-run status never see it (otherwise `add -A` would record it as an embedded repo).

**Pool sharing:** two runs share a slot today when their main commit matches. With companions
they must also match every companion's `(dest, commit)`; a slot whose companions differ is not
joined. Slot preference by commit stays as is.

**Results:** nothing inside a companion comes back (as with submodules); the run's output ends
with one `flightdeck: warning:` line per companion whose tree the run changed (tracked changes,
checked with `status --porcelain` under its own excludes), naming it. `ResultApplier` needs no
change: a companion is outside the tree or excluded from it.

**Retention:** companion stores are ordinary repo stores under `workspaces/<controller>/<root>/`,
listed by `host ls --disk` like any repo; a slot eviction deletes the companion worktrees with the
slot (`removeTree` follows no symlinks) and the next placement prunes the store's stale entries.
`host prune <repo>` of the main repo deletes its slots and so its companion worktrees; companion
stores stay until pruned by their own repo root (as today).

### Version skew

New `HostCapability.includeRepo = "include-repo"`. The controller refuses to send a snapshot with
companions to a host that does not advertise it (`include_repo_unsupported`, "update Flight Deck on
HOST"), or whose capabilities it does not know yet (`host_unavailable`), via
`SnapshotRef.unsupported(on:capabilities:)`, exactly like submodules. Both hostds advertise it.

### Errors (exit 125, one `flightdeck:` line)

`invalid_include_repo` (path is not in a git repo, is the main worktree or inside it, or a bad
dest), `include_repo_conflict`, `include_repo_unsupported`, plus every snapshot refusal of the
companion with its path named (`lfs_unsupported`, `submodule_dirty`, …).

## Part 2 — `on_online` for infra machines

- `[infra.<name>]` gains `on_online = "<shell command>"` (string; `InfraConfig.onOnline`).
- It runs **on the controller**, once per machine lifetime, the first time the machine reaches
  `ready` (both paths: `up`'s own `enrolling → ready`, and `markReady` when a relaunch adopts an
  enrolled machine). Lifetime = one `InfraMachine` record: a later `up` of the same name after
  `down` is a new machine and runs it again.
- "Once" is recorded in `infra.json` **before** the process starts (`InfraMachine.onOnline:
  OnOnlineRun? = { startedAt, finishedAt?, exitStatus?, log }`), so a crash or quit mid-hook never
  runs it twice; such a run is shown as interrupted (started, never finished). (Call: at-most-once
  over at-least-once; a prewarm run twice is waste, a provisioning step run twice can be harm.)
- How it runs: the user's login shell (`$SHELL` from the password database, as `ToolResolver`
  finds it), `-lc '<command>'`, cwd = the machine's `repoRoot` (the worktree whose config named
  it), in its own process group, detached from the `up` request: `up` and `run --on`'s auto-up
  return as soon as the machine is ready and never wait for the hook. Env: the login environment
  plus `FLIGHTDECK_HOST` (the paired host name, what `run --on` takes), `FLIGHTDECK_INFRA_NAME`,
  `FLIGHTDECK_INFRA_REPO` (repoRoot), `FLIGHTDECK_CLI` (this build's CLI) and that CLI's directory
  prepended to `PATH`; `FLIGHT_DECK_SESSION_ID` is **not** set, so its `flightdeck` calls act as a
  human shell (a tab-scoped id would tie its runs to a tab that may close).
- Output: `<state dir>/infra/<name>/on-online.log` (the machine's work directory, where its tofu
  logs live), stdout and stderr together, a header line with the command and time and a trailer
  with the exit status. `infra up` prints one progress line `on_online started (log: …)`.
- No timeout of its own (Call: a prewarm can legitimately take many minutes); it is SIGTERMed
  (then SIGKILLed after 10 s) when the machine is destroyed (`down`, Reaper) or the app quits.
- Failure (non-zero exit, a signal, or a spawn failure) is reported, never blocking: an
  `InfraNotifier` notification naming the machine and the log, the status in `infra ls`'s line for
  the machine (`on_online: running | ok | failed (exit N) | interrupted`), and the record. The
  machine stays `ready`; nothing retries.
- `recipe check` validates the key's type; the command itself is the user's.

## Testing

TDD per house rules. HostKit (`scripts/test-hostkit.sh`, macOS and Linux): `SnapshotRef` coding
(omitted when empty, old-peer decode), dest validation, Workspace placement (sibling and in-tree,
incremental: ignored output in the companion survives a re-apply, tree mismatch, rebuild of a
broken companion worktree, rediscovery not fooled by a sibling companion, sharing refused on a
different companion commit, in-tree dest excluded from the result commit), config parse of
`include_repos` and `on_online`. App: `DelegationServiceTests` (companion snapshots pushed before
`run.start`, merge and conflict rules, capability refusal, `exec` refusal, `sync` re-ships),
`DelegationLoopbackTests` (a real run over TLS whose command reads the sibling), InfraService tests
with fakes (hook runs once, record written first, not rerun on relaunch adopt, failure notifies
and leaves the machine ready, killed on down). Linux interop: `test-hostd-linux-interop.sh run`
extended or a sibling case. Docs: ARCHITECTURE (Delegated execution, Cloud infra hosts), the
delegate skill (`Resources/ClaudePlugin/skills/delegate/`), CLI help, FOLLOWUPS for what is left.

## Not in scope

Results coming back from a companion; companions for `exec`; a shared companion pool across
worktrees; retries or a timeout for `on_online`; running `on_online` for hand-paired hosts.
