# Flight Deck — Agent Operations

Runtime hazards and rituals specific to working on this repo *with an agent*. Everything here
was learned the hard way; each item names the failure it prevents.

For build mechanics see [BUILD.md](BUILD.md); for why the toolchain is odd, [TOOLING.md](TOOLING.md).

---

## 1. You are probably running in a session of the app you are editing

Flight Deck hosts terminal sessions, and Claude Code usually runs in one of them. The session
is **not** a child of the app: each tab is a detached `fd-abduco` daemon parented to launchd,
which the app attaches to.

```
launchd → fd-abduco (/tmp/flight-deck-<uid>/) → fish/zsh → claude   ← you are here
Flight Deck.app ··· attaches to the daemon's socket
```

Consequences:

- **Quitting, crashing or release-swapping Flight Deck does not kill your session.** The
  daemon, its shell and `claude` keep running; the relaunched app reattaches. Do not refuse a
  swap or a restart on the grounds that it would end the session running it — it will not.
- `pkill`-style cleanup aimed at "stray" `claude` or `fd-abduco` processes **can** reap the
  session issuing it. Match by session id or state root, never by name alone.
- While the app is down nobody can see or answer the session, so an agent that blocks on a
  prompt waits until it is back.

## 2. The release ritual

The canonical script is **`scripts/swap-release.sh`**; the deployed copy at
`~/Library/Application Support/Flight Deck/swap-release.sh` is *installed from* it. Edit the
repo copy and re-install — never the other way round.

```bash
# 1. Build Release
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project FlightDeck.xcodeproj -scheme FlightDeck \
  -configuration Release -derivedDataPath DerivedData build

# 2. Swap, detached so its log and timing don't depend on this tool call (the session
#    itself survives the app quitting either way — see §1)
nohup ./scripts/swap-release.sh <delay-seconds> <current-app-pid> >/dev/null 2>&1 &
```

**Before arming a swap, or any restart of the app (on this Mac or a host Mac):**
- no infra apply may be running: no `tofu`/`terraform` process whose parent is Flight Deck.app
  (`pgrep -fl 'tofu|terraform'`, then check each one's ppid);
- the Quarry autoscaler must not be mid-`UP`: `tail -2 /Users/me/Projects/Quarry/.testq/cloudq-autoscale.log`
  must not show an `UP:` without a later `UP ok` or `UP FAILED`;
- ideally no Flight Control landing is testing (`flightdeck landing status`): a swap ends its test run, which starts
  again, so the check saves that run's time (it can be hours) and keeps the landing off its one allowed cut-off;
  it prevents no damage (FOLLOWUPS, "Phase 3 final gate: what is left");
- the Quarry Gate Speed session gets a warning about 3 minutes before
  (`flightdeck peer send "Gate Speed" …`), and a host Mac's restart waits until it runs no
  delegated runs.

On 2026-11-09 a swap killed cloudq2's apply 2 minutes after AWS launched its instance, and the
relaunch cannot finish such a machine (FOLLOWUPS, "An app restart mid-apply strands a live instance").

What the script guarantees, and why each guarantee exists:

| Guarantee | The failure it prevents |
|---|---|
| Verifies the new bundle **without executing it** (executable + `Info.plist` + `codesign --verify`) | Flight Deck has no argv parsing — argv goes straight to `ghostty_init`. `--help` does *not* print usage; it **boots a second full app instance**, restoring every session and spawning duplicate `claude --resume` processes. |
| Only ever `open`s `/Applications/Flight Deck.app` — never the DerivedData bundle | *In this script*, a DerivedData launch would be a second live app on the **same state file**: both restore the deck, both spawn `claude --resume` for the same ids, and the duplicates collide in Claude's pid-keyed name registry — which is why `/rename Crashing` started returning `Crashing-valiant-quilt`. A DerivedData bundle run with `-FlightDeckStateDir` is a different matter and is safe; see §2's rule. The script has no scratch directory to point at, so for it the blanket rule holds. |
| Only relaunches if the app **was** running when the swap began | Don't spring a window on a machine where the user deliberately quit. |
| Stages via `ditto`, backs the old bundle up to `…/Flight Deck/backups/<ts>/`, restores on failure | A half-swapped `/Applications` with no working app. |
| Post-order signal walk (leaves → app), SIGTERM then SIGKILL | Children reparented to `launchd` become unkillable orphans. |
| Uses `ps -A`, not `pgrep -f` | `pgrep -f` matches nothing for this app in this environment; a silent no-match would swap the bundle out from under a live app. |
| Classifies the new bundle **Release / Debug / unknown** by static `otool -L` signals (`.debug.dylib` linkage, `Contents/PlugIns`) — never launches it — and refuses anything but a positively-confirmed Release build unless `FD_SWAP_ALLOW_DEBUG=1` | A Debug bundle installed at `/Applications`: it forks the fleet across two daemon roots (see below) so every restored conversation looks like it lost its last several turns, even though nothing is actually lost. |

Log: `~/Library/Logs/flight-deck-swap.log`. Rollback is printed at the end of every run.

**Before a rollback to a build that has no branches for intakes, land or stop every intake that has a branch.**
The older build still reads `swarms.json`, `locks/` and the landings, so no commit is lost and each branch stays.
But it knows no branch: it has no lane when it opens an agent, so it works that intake's open tasks in the main
checkout, without the code the branch holds, and nothing lands the branch. Let each landing end, or stop the
intake and keep its branch for the build that has them. A rollback while no project has a branch is safe.

**Before a Release build, rebuild the Linux hostd for BOTH architectures.** Run
`./scripts/build-hostd-linux.sh` with no arguments first. It writes
`build/hostd-release/installer.xcconfig`, which the Release config includes so the app embeds the
digest of that exact `SHA256SUMS`; a build from a one-architecture run (`build-hostd-linux.sh
aarch64`, or `test-hostd-install.sh`, which empties the directory and rebuilds aarch64 only)
would embed a digest the published release cannot match, and every pasted install command would
then refuse with "checksum mismatch". The script writes the xcconfig even after a partial run (a
known gap, in FOLLOWUPS), which is why a stale one-architecture xcconfig was deleted from the
host-foundation worktree. The
assets must then be uploaded, unchanged, as the GitHub release `hostd-v<MARKETING_VERSION>`;
**publishing is the maintainer's step**, no script does it, and it must use `--latest=false` so the
website's download link keeps pointing at the app release ([HANDOFF.md](HANDOFF.md), "Releasing the
Linux host").

### Debug bundles fork the fleet — the daemon-root split

`bundle_flavor()` returns one of three outcomes, each refused with its own wording unless
`FD_SWAP_ALLOW_DEBUG=1` is set:

| Flavor | Log | Notification |
|---|---|---|
| `debug` | `FATAL: new bundle is Debug, not Release — aborting, nothing changed.` | "Refused to install a Debug bundle — nothing changed" |
| `unknown` (`otool` missing, or `otool -L` failed) | `FATAL: could not determine build flavor (otool unavailable or unreadable) — refusing, nothing changed.` | "Refused to install a bundle of unknown flavor — nothing changed" |
| `release` | (proceeds) | — |

`unknown` gets its own wording rather than being folded into `debug` — calling an undetermined
bundle "Debug" would send the next person down the wrong path. The notification is best-effort:
a successful `osascript` call means the AppleScript ran, not that Notification Center rendered a
banner — delivery depends on the calling binary's notification permission. The log at
`~/Library/Logs/flight-deck-swap.log` is the reliable channel; the notification is the
convenience.

Why this refusal exists: `SessionDaemon.defaultDirectory()`
(`Sources/FlightDeck/SessionDaemon.swift:56`) keys the fd-abduco socket root on build flavor —
Release `/tmp/flight-deck-<uid>`, Debug `/tmp/flight-deck-debug-<uid>` — deliberately, so a
locally launched Debug build never reaps a released build's daemons. Before 2026-09-29
`sessions.json` was shared by both flavors too, so a Debug bundle installed at `/Applications`
restored the live sessions and attached them to whatever sat in the *debug* root. It now reads
`Flight Deck (Debug)/sessions.json` instead, so a Debug bundle there opens its own (usually
empty) deck. Nothing is lost either way: the live daemons keep running in the release root,
and reinstalling a genuine Release bundle restores them.

This doesn't conflict with the `-FlightDeckStateDir` guidance below: that flag redirects
`sessions.json` only, not the daemon root, so a Debug build launched in place with a scratch
state dir stays safe. The hazard above is specifically a Debug bundle *installed at*
`/Applications`, not one launched from `DerivedData/`.

Diagnose in one step:

```bash
rg -N 'new bundle:|flavor:' ~/Library/Logs/flight-deck-swap.log | tail
```

Recover by re-running the swap with a genuine Release bundle — the release-root daemons were
never touched, so nothing needs restoring beyond that.

**Operator env vars:**

| Var | Purpose |
|---|---|
| `FD_SWAP_NEW_APP` | Overrides which bundle path gets installed. Exists so the flavor guard can be exercised against a known-debug bundle without editing the script. |
| `FD_SWAP_CHECK_ONLY=1` | Runs every pre-swap check (executable, `Info.plist`, `codesign --verify`, flavor) and exits before staging — nothing touched. This is the pre-flight. |
| `FD_SWAP_ALLOW_DEBUG=1` | Escape hatch: installs a Debug or unknown-flavor bundle anyway, logging `FD_SWAP_ALLOW_DEBUG=1 — installing a Debug bundle anyway, override recorded` (or the unknown-flavor equivalent). Essentially never use it — it is exactly what forks the fleet across daemon roots, above. |

These variables never reach the relaunched app: the script launches it with `env -u FD_SWAP_*`,
and Flight Deck itself unsets every `FD_SWAP_*` variable
(`LaunchLocale.scriptOnlyPrefixes`) at startup, so no tab inherits them. Set them per command, as
shown below, never `export` them.

Pre-flight, before arming a swap:

```bash
FD_SWAP_CHECK_ONLY=1 ./scripts/swap-release.sh
```

**Rule: never launch a `DerivedData/` bundle against the real state directory.** The danger
was never the bundle's location — it is two live apps sharing
`~/Library/Application Support/Flight Deck/sessions.json`. Both restore the same deck, both
spawn `claude --resume` for the same session ids, and the duplicates collide in Claude's
pid-keyed name registry.

**`-FlightDeckStateDir <path>` removes that entirely**, which is what it exists for
(`FlightDeckApp.swift`). Point it at a scratch directory for a fresh deck, or at a *copy* of
the real `sessions.json` to reproduce a specific deck — either is safe, and the choice makes no
difference to the isolation. The real state file is never opened, so no session is restored
twice and nothing collides.

```bash
open -n "DerivedData/Build/Products/Debug/Flight Deck.app" \
  --args -FlightDeckStateDir /tmp/fd-scratch
```

Note `-FlightDeckStateDir` redirects `sessions.json` only. Preferences still resolve to the
shared `UserDefaults` domain, so a debug run can still change a real preference, unless
`-FlightDeckPreferencesSuite <name>` gives it a domain of its own for `preferences.v1`.

**Quitting the Debug app does not undo a collision.** Its daemons are detached (children of
launchd, not of the app), so every session it restored keeps a live fd-abduco daemon in
`/tmp/flight-deck-debug-<uid>/` with its own shell and `claude --resume` inside, long after the
app is gone. The symptom is "two fd-abduco processes" per session in Activity Monitor. On
2026-09-28 one Debug launch from a worktree had left 54 such daemons and 52 duplicate agents
running for a day. Nothing attaches to them, so they sit idle, but each one holds a second
live process on the same transcript.

Diagnose — debug daemons whose session id also has a release daemon are duplicates:

```bash
ps -axo command | rg -o 'flight-deck-debug-[0-9]+/[0-9a-f-]{36}' | wc -l
ps -axo command | rg '^claude .*--plugin-dir .*/DerivedData/'   # agents from a dev bundle
```

Before reaping, check for any debug session with **no** release twin: it was created inside
the Debug app and is absent from `sessions.json`, so its only handle afterwards is
`claude --resume <id>` (its transcript is on disk and survives). Then reap with SIGTERM,
never SIGKILL: agents first, so each closes its JSONL cleanly (a SIGKILL mid-append can tear a
line in a file the live twin is still writing), then the daemons, so each runs its atexit
handler and unlinks its socket and `.pid` sidecar. Write it in bash — in zsh an unquoted
`$pids` does not word-split, so the kill silently gets one invalid argument:

```bash
bash -c 'kill -TERM $(pgrep -f "^claude .*--plugin-dir .*/DerivedData/")
         sleep 2
         kill -TERM $(pgrep -f "/tmp/flight-deck-debug-$(id -u)/fd-abduco -c")'
rm /tmp/flight-deck-debug-$(id -u)/fd-abduco && rmdir /tmp/flight-deck-debug-$(id -u)
```

The release root is never touched. When
counting survivors, don't `pgrep -f` a pattern from inside `bash -c '…'` — the wrapper's own
argv matches and reports phantom processes.

The swap script's own "never `open`s the DerivedData bundle" guarantee above is narrower and
still correct: it runs unattended against the live deck, where there is no scratch directory in
play and a second instance would be exactly the collision described.

## 3. Process hygiene

- Orphaned `claude` processes are a real, recurring failure mode. `SessionReaper` +
  `ProcessTree` exist to reap a session's tree (SIGHUP → SIGTERM → SIGKILL with deadlines)
  before the surface is freed and before quit.
- Process identity is read via `sysctl`, not `libproc`, and start times gate the kill so a
  recycled pid is never signalled. Don't "simplify" that.
- `scripts/hangwatch.sh [outdir]` auto-captures a symbolicated stack sample when the main
  thread stalls (beach ball). Leave it running, use the app, samples land in the outdir.

### The host daemon (`flightdeck-hostd`)

Flight Deck can run a second long-lived process of its own: the **hostd**, which lets other Flight
Decks pair with this machine and run `host info` against it. It is a LaunchAgent
(`dev.flightdeck.hostd`, registered through `SMAppService` from Settings → Hosting), a child of
`launchd` and not of the app, so quitting or swapping Flight Deck does not stop it and it
survives `swap-release.sh`. It listens on **47410** (the host connection) and, only while a
pairing window is armed, on a second port (47411; a Mac falls back to an ephemeral one when
47411 is taken — including by a test that binds it), and it
keeps an admin socket at `<state root>/admin.sock`.

It ships as its own helper app, `Flight Deck.app/Contents/Library/LoginItems/Flight Deck Host.app`
(bundle id `dev.flightdeck.hostd`, `LSUIElement`), executable `flightdeck-hostd`. Through the
build that kept it bare at `Contents/MacOS/flightdeck-hostd`, a host Mac could not open Flight Deck
at all: hostd's `NSApplication` checked in with LaunchServices as `dev.flightdeck.FlightDeck`, so
`open -a`, Finder and the Dock activated hostd instead of launching the app.

- **After installing the first build with the helper layout over an older one, toggle Hosting off
  and on** on a host Mac. The registered agent's job was loaded with the old `BundleProgram`, a
  path the new bundle no longer has, so a restart of that job cannot find its binary until the
  agent is re-registered (inferred from how launchd loads a job; not observed live).

- **Stop it with the Hosting toggle** (Settings → Hosting → "Let other Macs use this Mac" off), or
  from a shell: `launchctl bootout gui/$UID/dev.flightdeck.hostd`. It exits 0 on SIGTERM and
  unlinks its admin socket. Do not `kill -9` it, least of all mid-pairing: the admin socket file
  is left behind, and a window that was armed dies with the code the user was reading.
- **Debug and Release share ONE hostd.** The label, port 47410 and the state root
  (`~/Library/Application Support/Flight Deck Host`) are the same in both, so there is no
  "Debug hostd". Enabling Hosting from a Debug build registers the agent from that bundle, so a
  Release build may find it already registered and running the other build's binary (inferred
  from the shared label; not observed live). If hosting looks wrong after switching builds, toggle it off and on from the
  build you mean to use. This is unlike `sessions.json`, which Debug splits off on purpose (see
  "Debug bundles fork the fleet").
- **On a Linux host, list and revoke from a shell:** `flightdeck-hostd controllers` prints each
  paired controller as `SLOT<TAB>NAME<TAB>PAIRED-AT` (`--json` for JSON); `flightdeck-hostd revoke
  SLOT` unpairs one and cuts its live connection. Both exit 2 when hostd is not running. A Mac host
  does the same from Settings → Hosting.
- **"Keep this Mac awake while plugged in" is hostd's, not the app's.** Settings → Hosting writes
  it through the admin socket into `<state root>/hosting.json`; the hostd reads that file at launch.
  While it holds, `pmset -g assertions` lists `Flight Deck hosting: keep awake while plugged in`
  twice (system and display). A hostd older than the app shows "older than this app" under the
  toggle; restart the hostd so it runs the new binary.
- **Never launch the hostd binary or `Flight Deck Host.app` by hand from `DerivedData/` to "try it".** It binds 47410 and
  the admin socket in the real state root, which belong to the live hostd.
- Interop tests (`test-hostd-linux-interop.sh`) bind fixed ports (47410, 47411) and share the
  package's one `.build`: **never run two at once, and never alongside `test-hostd-linux.sh`.**
  The loser reports a bind failure or a corrupted build tree that has nothing to do with its code.
  They also fail if a real hostd is already holding 47410 on the same machine.
- **Turn Hosting off before `test-hostd-linux-interop.sh run` (and `serve`).** Both publish the
  container's hostd on `127.0.0.1:47410`, the port this Mac's own hostd listens on whenever
  Settings → Hosting is on. With both up, the publish fails, or the Darwin side of the gate dials
  the live hostd instead of the container; either way the failure says nothing about the code.
  `FD_INTEROP_PORT` moves the gate to another port when Hosting has to stay on.

### Delegated runs (sub-project C)

With Hosting on, this Mac runs other Macs' `flightdeck run|up` commands, and its own tabs can send
theirs elsewhere. Four consequences for anyone working here:

- **The hostd runs user commands that outlive the app.** A delegated run or service is a process
  group under the hostd, not under Flight Deck, so quitting or swapping the app does not stop it. A
  service (`up`) runs until `down`, until its tab closes, or until no controller has been connected
  for its orphan timeout (30 minutes by default). Stopping the hostd (the Hosting toggle,
  `launchctl bootout`, an update that restarts it) stops its work cleanly: on SIGTERM it downs
  every service, running its `down` command, and cancels every run within launchd's 20 s exit
  timeout, and a hostd that crashed kills the process groups it had recorded when it next starts.
  To see what is running, `flightdeck ps` from a plain shell on the controller lists every tab's
  runs.
- **Screen runs keep the display awake.** While a `screen = true` run holds the host's screen, the
  hostd holds a display-sleep assertion and shows a "don't touch" panel; every run also holds an
  idle-sleep assertion. `pmset -g assertions` names them (`Flight Deck screen run <id>`,
  `Flight Deck run <id>`). A run that never ends keeps the Mac awake until it is stopped
  (`flightdeck stop <id>` from the controller) or Hosting is turned off.
- **Agent tabs get route shims.** Every tab's `PATH` starts with
  `<state dir>/route-shims/<session id>/` (Debug: under `Flight Deck (Debug)/`), and the shell's
  startup snippet puts it back in front after the user's own profile has run. In a project whose
  `.flightdeck/delegate.toml` has `[[route]]` rules, a matching command typed by an agent (say
  `xcodebuild test …`) runs on a host, not here. `FLIGHTDECK_NO_ROUTE=1` (any non-empty value other
  than `0`) bypasses routing for that command. This repo has no `delegate.toml`. Its submodules
  delegate if they are clean and pushed and the host can reach their URLs (ARCHITECTURE.md,
  "Submodules").
- **Debug builds do not write `~/.codex`.** A Debug codex start skips installing the `delegate`
  skill into the real `~/.codex/skills/` (it logs once); only a Release build installs or
  refreshes it. A Debug build that predates this fix did write it, and the next Release start
  rewrites it.

### Cloud machines (sub-project E)

`flightdeck infra up` and `run --on <infra name>` create real machines in the user's AWS or GCP
account. They cost money by the hour, and every guard below exists because the failure is a bill.

- **Never run `scripts/test-infra-live.sh` unasked.** It creates a real machine (the smallest
  type, a 15-minute TTL: cents) and refuses without `FD_INFRA_LIVE=1`; setting that variable
  yourself is not the user asking. The same goes for `flightdeck infra up`, an `auto_up` run and
  the setup sheet's **Test** button. Everything else about infra is tested without a cloud: the
  unit suites fake every seam, and `test-infra-presets.sh` runs `tofu test` on mock providers.
- **Never delete or hand-edit `infra.json`, `infra-ledger.json`, `infra-controller.json` or
  `infra/<name>/`.** The workdir holds the machine's OpenTofu state: delete it and `infra down`
  can no longer destroy what it created, so the machine runs on (until its TTL) as an orphan.
  `infra-controller.json` holds this state directory's controller id: delete it and every
  machine this build made becomes another controller's, invisible to its orphan scan.
- **Debug and Release are separate controllers.** Each state directory mints its own
  `controllerID`, so a Debug build neither lists nor reaps nor "orphans" the Release app's
  machines, and the reverse. Look for a machine from the build that created it.
- **Finding and destroying orphans.** `flightdeck infra ls --orphans` lists every resource that
  carries this controller's `flightdeck-owner` label but no workdir knows, as `KIND:ID`
  (`instance:…`, `security-group:…`, `firewall:…`); `flightdeck infra down --orphan KIND:ID`
  deletes one. "orphans: none" is printed only when every account was read; an account it
  could not scan is named with the reason instead (`could not scan aws: …`), which means *look
  again*, not *clean*. `flightdeck infra doctor` includes the same scan. A machine still in
  `infra ls` (say `failed`) is not an orphan: `flightdeck infra down <name>` destroys it, and
  the Reaper already retries a failed destroy (1, 5, 15, then every 30 minutes).
- **If Flight Deck itself is gone** (the state directory lost, another Mac), find the machines
  in the cloud console by label: AWS resources tagged `flightdeck-owner`, GCE instances labelled
  `flightdeck-owner` and firewall rules whose description starts `flightdeck-owner=`, all named
  `fd-…`. They still die at their TTL on their own (AWS's on-machine timer; GCP's
  `max_run_duration`), but a security group or firewall rule left behind only goes when deleted.
- **Quitting the app does not stop a machine, and that is fine.** The TTL is enforced on the
  machine too, so a quit, a sleeping Mac or a lost laptop cannot leave one running past it; on
  relaunch the app adopts or destroys every machine it was in the middle of creating.

## 4. State: where it lives, what never to delete

| What | Where |
|---|---|
| Sessions, projects, order, collapse, pins | `~/Library/Application Support/Flight Deck/sessions.json` (atomic write) |
| Preferences (`preferences.v1`) | `UserDefaults`, domain `dev.flightdeck.FlightDeck` |
| Window geometry | `UserDefaults` + `~/Library/Saved Application State/…` |
| Paired hosts (controller side) | `~/Library/Application Support/Flight Deck/hosts.json` (never in `sessions.json`); their secrets in the login Keychain, service `dev.flightdeck.host`, one item per slot |
| Paired controllers (host side) | `~/Library/Application Support/Flight Deck Host/controllers.json`, mode 0600 in a 0700 directory (Linux: `$XDG_DATA_HOME` or `~/.local/share/flightdeck-hostd`) |
| Delegated runs (controller side) | `~/Library/Application Support/Flight Deck/delegation.json` (the run registry), `delegation/` beside it (each run's output copy and result bundles), `route-shims/<session id>/` (per-tab shims, rebuilt at launch) |
| Delegated work (host side) | Under the hostd's state root: `workspaces/<controller slot>/` (object stores and checkouts, cleared only by `flightdeck host prune`) and `runs/<id>/` (spooled output, pruned after 24 h) |
| Flight Control's swarms, locks and branches | `~/Library/Application Support/Flight Deck/`: `swarms.json`, `locks/`, `closes/` (the commit each task was closed at), `landings/`, and the logs in `lane-setup/` and `landing-tests/`. A project's settings for separate branches are in the project, `.flightdeck/lanes.json`; the approval of their commands is in Preferences |
| Cloud machines (controller side) | `~/Library/Application Support/Flight Deck/infra.json` (the machines), `infra-ledger.json` (spend, kept after a machine is gone), `infra-controller.json` (this state directory's controller id), `infra/<name>/` (each machine's OpenTofu workdir **and state**); the Tailscale OAuth client in the Keychain. Managed tools under `tools/` beside them, except the AWS CLI, under `~/Library/Caches/dev.flightdeck/tools/aws` |

- **Never `defaults delete dev.flightdeck.FlightDeck`.** It nukes preferences; it used to nuke
  every session too, on every smoke run. Delete individual geometry keys only — the list
  `smoke.sh` uses is the correct one.
- Sessions moved *out* of `UserDefaults` deliberately: `defaults delete` is a routine debugging
  gesture, `cfprefsd` coalesces writes so a `SIGKILL` can drop the last one, and the snapshot
  grows with sessions × projects.
- **`kSecAttrAccessible` on the host secrets is probably advisory.** `HostSecretStore` sets
  `AfterFirstUnlockThisDeviceOnly`, but the macOS file-based login keychain (which an
  unentitled app uses) does not appear to enforce data-protection classes the way the iOS
  keychain does. Treat the Keychain as "an app-ACL-protected file", not as hardware-bound. Not
  verified against a data-protection keychain.
- Test isolation is the **`-FlightDeckResetState YES`** launch argument, not deletion. It makes
  the app start from a fresh slate without touching anything stored.

## 5. Tests

```bash
./scripts/test-unit.sh     # on the UI-test Mac, NOT throttled — your normal TDD loop
./scripts/smoke.sh         # GUI UITest, on the UI-test Mac; ends with "SMOKE PASS"
```

### The unit suite runs on that Mac too

The unit suite is not headless: `*LiveTests` classes open real windows (a `ParkedWindow` at
-10000 plus `orderFrontRegardless`), `NSHostingView` renders run, and the menu-bar lane puts up a
SwiftUI app. So `test-unit.sh` hands off to `scripts/test-unit-remote.sh` by default, with the same
knobs (`FD_TEST_FILTER=ClassA,ClassB/testX`, `FD_SKIP_BUILD=1`, `FD_TEST_SHARDS`,
`FD_SKIP_MENUBAR`), the same `** SHARDED UNIT RUN PASSED/FAILED **` summary and the remote run's
exit status. `FD_TEST_LOCAL=1` is the local path (it opens windows on this screen; the remote copy
runs with it set, which is what stops the hand-off recursing). An unreachable host fails; it never
falls back to this Mac. The hand-off also sets `FD_LIVE_WINDOWS=1`; a class that must never open its
window here, such as `BugReportSendClickLiveTests`, skips without it.

| What it does | Why |
|---|---|
| `build-for-testing` HERE | This Mac has the toolchain, the vendor artifacts and the signing team. |
| rsync the checkout and `Build/Products/Debug` to the SAME absolute path on the UI-test Mac (minus `.git`, `DerivedData` intermediates, `scripts/local.env`; `vendor/fd-abduco-artifacts` as a real directory) | "Needs this Mac's state" means the bundle bakes in the checkout's path: tests find fixtures, scripts, docs and Sources through `#filePath`, and `fd-abduco` and the scripts through the working directory; the bundle's rpath names its own `PackageFrameworks`. Same path = nothing to rewrite, and each worktree's copy stays separate. |
| Ship this Xcode's `xctest` and test frameworks as `~/flightdeck-uitests/xctest26/`; `FD_XCTEST_SHIM` points `test-unit.sh` at them | The remote Xcode is older. Proven with `DYLD_PRINT_LIBRARIES`: the `xctest` that runs is the shipped one, XCTest is the copy embedded in the app's `Contents/Frameworks`, the rest from the shim. |
| Compile the menu-bar harness here (`FD_MENUBAR_BUILD_ONLY`), run it there (`FD_MENUBAR_PREBUILT`) | The older `swiftc` cannot read this Xcode's modules. The lane runs on the UI-test Mac and passes. |
| Hold the same remote `.lock` as `smoke-remote.sh`, without its throttle | A unit run never overlaps an XCUITest run or another worktree's unit run. |
| Reap on exit: test-unit/xctest/harness processes of this checkout, `fd-abduco` daemons under the Debug root `/tmp/flight-deck-debug-<uid>`, then the lock | Same as `smoke-remote.sh`; the release root holds the UI-test Mac's own sessions and is never touched. |

`test-opencode-live.sh` and `test-hostd-linux-interop.sh` pin `FD_TEST_LOCAL=1`: they need this
Mac's credentials and docker, and open no window.

**macOS 15.7 on the UI-test Mac (this Mac is on 26; the app targets 14).** Five tests failed only
there, and each was a real difference between the OSes, which is why that Mac is worth running on:

- `FleetSlotAttributionTests`, `FleetDeviceNamingTests.testRenamingThePhoneItselfShowsUpOnTheNextAttach`,
  `HostTransportLoopbackTests.testRevokingOneControllerLeavesTheOtherConnected` and
  `HostLinkTests.testServerStopMarksOfflineAndRestartRecovers` (it failed 17 of 20 runs alone):
  one product bug. macOS 15 resumes TLS sessions, and a resumed session skips PSK selection, so
  `FleetPSKIdentities` never hears of the connection and `slot(of:)` is nil (a phone unattributed;
  the macOS hostd drops the connection, which read as "listener rebuild resets the survivor").
  Fixed in `FleetTLS.parameters` by turning resumption and tickets off on identity-recording
  listeners. Cancelling an `NWListener` does not reset accepted connections on 15.
- `ProjectViewIntakeListLiveTests.testCollapseSlidesOverTheDetailAndIsRememberedPerProject`: the
  toolbar's trailing inset is 4 pt narrower on 15 (the test now compares against the other items),
  and the detail pane did resize every frame there, because `.animation(nil, value:)` does not stop
  an ambient `withAnimation`. The column now carries its own animation and the toggle sets state
  with none.

### Finding what makes the UI-test Mac beep (`FD_TRACE_BEEPS=1`)

A "you can't do that" beep on the UI-test Mac is AppKit's `NSBeep` (it ends in
`AudioServicesPlayAlertSound`): `NSSound.beep()`, a key no responder handles (`noResponder(for:)`),
`deleteBackward` or `moveLeft` at a text boundary, a menu action validated off. Nothing in the
logs says which test did it, so `scripts/beeptrace/BeepTrace.m` records it. It is a dylib that
interposes `NSBeep` and the `AudioServices` alert calls (dyld `__DATA,__interpose`; AppKit's own
call to its own `NSBeep` cannot be interposed, the call underneath it can) and appends, per beep,
the time, process, the running XCTest case (an `XCTestObservation` observer) and a 30-frame
symbolicated backtrace to a log, then calls through. Opt-in; off by default; nothing ships it
otherwise.

```bash
FD_TRACE_BEEPS=1 ./scripts/test-unit.sh    # every xctest shard, the serial lane and the menu-bar harness
FD_TRACE_BEEPS=1 ./scripts/smoke.sh        # the XCUITest runner AND the app under test
```

The log comes back as `DerivedData/fd-test-shards/beeps.log` (unit) or
`DerivedData/smoke-remote/beeps.log` (smoke), and the run ends with `scripts/beeptrace/report.py`'s
tally, one row per test and call site, then `BEEPS: <n>`. Every traced process writes one `LOAD`
line, so a log with no `BEEP` lines is the pass and proves the tracer was in the processes. The
app under test has no XCTest, so its beeps are given the test case that was running at that
moment, read from `run.log`'s suite start times and case durations. `fd_beep_count()` is exported for a test that wants the count,
`dlsym(RTLD_DEFAULT, "fd_beep_count")`, NULL when not traced.

Measured 2026-10-15: the whole unit suite (7318 cases, six shards, the serial lane, the menu-bar
harness) and the smoke UI suite beep zero times. The beeps heard on that Mac came from a UI test
that typed arrows, Tab and text before the plan editor had taken focus: `NSWindow.keyDown` with no
responder is `noResponder(for:)`, so every key was a beep (9 in 11 s, ~10/min for as long as the run
looped). The system log names it without the tracer: `log show --last 1h --predicate 'process ==
"systemsoundserverd" AND eventMessage CONTAINS "Incoming Request"'` lists each alert sound and the
client process that asked. A UI test that types should prove its first key landed (the
value changed, the caret moved) before it sends the rest, not click and fire blind.

Code that beeps on purpose goes through an injectable seam (`PlanLinks.beep`), so a test is silent
and can assert it beeped. Do not mute the UI-test Mac or touch its sound settings.

### The UI suite runs on another Mac

`smoke.sh` hands off to `scripts/smoke-remote.sh`, which runs the suite on the dedicated UI-test
Mac (`FD_UITEST_HOST`, set in the git-ignored `scripts/local.env`), because an XCUITest run seizes the
foreground for minutes and fires key events into whatever holds focus: on this Mac the user's
typing landed in the test as phantom failures and the machine was unusable for the run. What
it does, and the failure each step prevents:

| Step | Why |
|---|---|
| ssh probe, 5 s timeout; on failure, `SMOKE FAIL` naming `FD_SMOKE_LOCAL=1` | Falling back to a local run would take over this screen without warning. |
| `mkdir` lock at `~/flightdeck-uitests/.lock` on the UI-test Mac, waited on for up to 20 min; broken when older than 45 min | Every session on this Mac shares one UI-test Mac. Two runs at once rsync products over each other mid-run and fight over its one foreground. |
| Throttle stamp `~/flightdeck-uitests/.last-run`, also on the remote | smoke.sh's one-run-per-120s cap (`FLIGHTDECK_TEST_THROTTLE`), shared by every caller instead of per-machine. |
| `build-for-testing -only-testing:FlightDeckUITests` **here** | This Mac has the vendored artifacts and the signing team. |
| rsync `DerivedData/Build/Products/` to `~/flightdeck-uitests/DerivedData/Build/Products/`, without `*.a`, `*.o`, `*.swiftmodule`, `include` | ~266 MB the first time, incremental after. The path must contain `/DerivedData/`: `assertFlightDeckIsFrontmost` tells the app under test from an installed Flight Deck by that string. |
| Ship this Xcode's test frameworks as `Products/xctest26/` and rewrite the xctestrun (`scripts/patch-xctestrun.py`) | See below. |
| `TEST_RUNNER_*` written into the xctestrun, prefix stripped | `xcodebuild` forwards them only from its own environment, and an ssh session has none of this shell's, so a hunt case would silently SKIP. |
| Clears the same window-geometry keys smoke.sh clears, on the remote | Same reason as locally: a saved frame can park the window off the primary display. |
| `xcodebuild test-without-building` there (~4 min); log and `.xcresult` copied back to `DerivedData/smoke-remote/`, the log also appended to `scripts/.smoke.log` | Same summary contract and exit status as smoke.sh. |
| An EXIT trap reaps the run's leftovers, then releases the lock | A UI run leaves detached `fd-abduco` daemons in `/tmp/flight-deck-debug-<uid>` (four per run), some with a real `claude` inside. Agents get SIGTERM first, then daemons, as in §2. The release root `/tmp/flight-deck-<uid>` and the remote's hostd LaunchAgent belong to that Mac's own use and are never touched. |

**The `xctest26` shim, and re-shipping it.** The UI-test Mac's Xcode (16.1 at the time of
writing) is older than this one. The xctestrun this Mac writes resolves XCTest through
`__SHAREDFRAMEWORKS__`/`__PLATFORMS__`, which the remote xcodebuild expands to ITS Xcode, so the
runner — built against this Xcode's XCTest — loaded the old copy and died before any test ran
(`Symbol not found …typeKey… in SharedFrameworks/XCTest.framework`). So this Xcode's
`MacOSX.platform/Developer/Library/{Frameworks,PrivateFrameworks}/*.framework` and
`usr/lib/*.dylib` (~36 MB) travel as `Products/xctest26/`, and the patch points
`DYLD_FRAMEWORK_PATH`/`DYLD_LIBRARY_PATH` at them in place of the remote Xcode's paths (without
`usr/lib` the error is `Library not loaded @rpath/lib_TestingInterop.dylib`). The Main Thread
Checker insert is dropped for the same reason. The shim is stamped with this Xcode's build
number and re-shipped automatically when it changes, so **upgrading Xcode on this Mac needs no
manual step**; the first run after an upgrade just copies the 36 MB again. Upgrading the remote
Xcode to match would make the shim unnecessary, but it stays harmless.

**Environment differences on the UI-test Mac.** It has a real `claude` and `codex` on PATH and
logged in, which the claude and codex investigations need. Its codex must be at least
`CodexProcessTransport.minimumVersion` (0.142.4); an older one fails both codex tests with
"creating a codex session added no row". `testSessionReattachesWithScrollbackAfterRelaunch`
launches with `SHELL=/bin/sh` and launchd's bare PATH so its session cannot start a real claude
(see `agentlessShellEnvironment`). It runs macOS 15, whose sidebar geometry and accessibility
frames differ from macOS 26's, and a shorter screen: the failures that causes are listed, with
their diagnosis, in FOLLOWUPS.md, "UI suite on the UI-test Mac". A red run there is not
automatically your regression; compare against that list first.

**The UI-test Mac is also somebody's desktop, and two of its states fail every click-driven
case.** Read the run's recording (the `.mp4` attachments, `xcrun xcresulttool export
attachments`) before you suspect the app:
- *A floating alert from another app.* On 2026-10-07 a Little Snitch connection alert ("Flight
  Deck wants to connect to api.anthropic.com", badged TERMINATED: its process had already
  exited) sat over the Settings toolbar for hours. Every click on the Flight Control tab hit the
  alert, so all six `RoutingUITests` and `CapacityUITests` failed with "the Flight Control tab
  did not open", on every commit. The Flight Control classes now refuse to click a tab or
  section that a Little Snitch, system-alert, SecurityAgent or f.lux window covers, and fail naming
  that window (`clickUnlessCovered`): a click that lands on such an alert can answer it. Only a
  person at that Mac can dismiss it, or add the rule that stops it recurring.
- *A locked screen or a sleeping display.* Every case fails at launch with "Failed to activate
  application … (current state: Running Background)". `pmset -g log` on the UI-test Mac shows
  "Display is turned off" at the time.

**Variables:** `FD_UITEST_HOST` (ssh destination, required), `FD_UITEST_SSH_KEY` (optional;
ssh's defaults otherwise), both read from the environment or the git-ignored `scripts/local.env`
(template: `scripts/local.env.example`; no host is committed, the repo is public),
`FD_SMOKE_LOCAL=1` (the old local run — it takes over this screen, so only
with the user's say-so).

- `test-unit.sh` runs the app-hosted bundle in-process via `xcrun xctest` (symlinking the host
  dylib) because `xcodebuild test` would try to *launch* the app and dies with
  `DVTAssertions: Assertion failed: childPID > 0` outside a GUI login session.
- **To run one test class, use the DOT spelling — `-XCTest FlightDeckTests.SomeClass`, never
  `FlightDeckTests/SomeClass`.** The slash is `xcodebuild -only-testing:`'s spelling and the one
  a hand reaches for, and under `xctest` it **runs zero tests and reports success**. Measured
  here on the same bundle in the same second:

  ```
  -XCTest FlightDeckTests/ChoiceDialogTests    Executed 0 tests   ("Selected tests" passed)
  -XCTest FlightDeckTests.ChoiceDialogTests    Executed 21 tests, with 0 failures
  ```

  That matters most when mutating: a mutation "verified" through the slash spelling produces no
  failures and looks proven, when nothing ran at all. **Report the executed count beside every
  mutation result**, and read a zero as a broken filter rather than as a clean suite. Run it the
  way `test-unit.sh` does — the same `DYLD_FRAMEWORK_PATH` and the resolved `xcrun --find
  xctest` binary — or the bundle fails to load for an unrelated reason.
- **Do not loop `smoke.sh`.** The UI-test Mac is one machine shared by every session, held
  under a lock for the length of a run, and capped at one run per 120s
  (`FLIGHTDECK_TEST_THROTTLE=0` for a deliberate one-off). With `FD_SMOKE_LOCAL=1` it seizes
  THIS Mac's foreground instead and fires key events into whatever holds focus, so the user's
  typing lands in the test as phantom failures; `scripts/throttle.sh` caps that path.
- **To chase a flaky assertion, isolate it — do not re-run the suite.** `TerminalSmokeTests` is
  deliberately one test function of `runActivity` groups, so `-only-testing:` cannot target a
  single behaviour. Re-running the whole thing is also weak evidence: at a 20% failure rate,
  five clean runs still pass by luck 33% of the time. Instead add a hunt case that loops the
  suspect sequence inside ONE launch and is `XCTSkipUnless`-gated so normal runs pay nothing —
  `testPermissionBypassConfirmationUnderChurn` is the worked example, at 20 samples in ~107s
  (1.2% luck) against ~23 min for the same power via the suite.
- **Gate hunt cases on a `TEST_RUNNER_`-prefixed variable.** `xcodebuild` does not forward
  arbitrary shell environment into the UI-test runner process; it forwards only `TEST_RUNNER_*`,
  stripping the prefix. A bare `FOO=1` leaves the case **silently skipped**. On the remote
  path `smoke-remote.sh` writes them into the shipped xctestrun, prints the skipped count, and
  ends `SMOKE SKIPPED` (exit 5), not `SMOKE PASS`, when `FD_UITEST_ONLY` names classes and
  every selected case skipped. The local `FD_SMOKE_LOCAL=1` path has no such check: there,
  grep `scripts/.smoke.log` for `skipped`.
- The first UITest run on a machine needs a one-time TCC grant ("XCTest is trying to Enable UI
  Automation"). The UI-test Mac already has it.
- **Output discipline:** `smoke.sh` sends all `xcodebuild` output to `scripts/.smoke.log` and
  prints a compact summary, because dumping it floods an agent's context window. Keep it that
  way; read the log on failure.

## 6. Worktrees

- A fresh worktree **cannot build**: `vendor/ghostty-artifacts/` is git-ignored, so there is no
  `GhosttyKit.xcframework` and linking fails before any Swift compiles. Either run
  `scripts/build-libghostty.sh` there, or make `vendor/ghostty-artifacts/` a **real directory**
  and symlink the framework *inside* it (a symlink at the directory itself isn't matched by the
  trailing-slash ignore pattern and shows up untracked).
- Pass `-derivedDataPath DerivedData` to every `xcodebuild`. Without it, two checkouts race in
  the shared `~/Library/Developer/Xcode/DerivedData`, deleting each other's app mid-launch.
- **quillmap mutators are unsafe in a worktree** — they report success while writing to the main
  checkout. Use the built-in `Edit` there.

### Flight Control's own worktrees (`<repo>.fc/`)

When a second intake runs in a project that is set up for it, its agents work on a branch of their own.
Flight Deck makes and removes everything in `<repo>.fc/`, the folder beside the repository:

| Folder | What |
|---|---|
| `<repo>.fc/<slug>-<id8>` | One intake's worktree, on the branch `fc/<slug>-<id8>`. The branch can hold the only copy of finished work |
| `<repo>.fc/_landing` | Where a branch is merged with main and the project's tests run, with no branch checked out |

- **Nobody works in `_landing` by hand.** Every landing starts with `git checkout -f` and `git clean` there,
  so your edits and new files there are lost. A new file there can also stop a landing. Only the Integrator's tab
  works in it, when Flight Deck asks it to.
- **Never delete, move, rename or prune these folders, and never delete an `fc/` branch.** To see what one
  waits for, run `flightdeck landing status`. Once main has all of its work, Flight Deck moves the folder to
  the Trash and deletes the branch itself.
- **A swap during a landing ends its running tests, and they start again.** The tests run in a session of their own
  (`POSIX_SPAWN_SETSID`) but stay a direct child of the app, and `swap-release.sh` ends every descendant of the app.
  They write no result, so they count as cut off, not as failed, and the next look starts them again from the
  beginning. The second cut-off in one landing halts it ("the tests were cut off twice"): two swaps in a row during
  one test run stop the landing, and Retry starts it again. When the app alone quits or crashes, the tests go on and
  the new app reads their result; it runs them again only when files in `_landing` changed while no app watched,
  and does not count that against the landing.
- **If your tab works in one, commit there, on its branch.** Work on another branch never lands, and the swarm
  pauses. Do not merge main into it or it into main: Flight Deck does both.
- **Never copy `.beads` into a worktree.** A `beads.db` there silently becomes a second task store. `br` uses
  the main checkout's from any of these folders.
- **Leave the main checkout on its main branch.** A landing waits while it is on another one.
- **Your own worktrees can switch branches off.** If two worktrees that were used in the last 7 days each name a
  different task of the project (by folder or branch name), Flight Deck takes it that the project's agents use
  worktrees of their own, and a second intake shares main there. Worktrees in `<repo>.fc/` and branches `fc/…`
  are Flight Deck's and never count, so put any tooling of your own that makes worktrees there too. In Settings →
  Flight Control → Routing, "Set Up Anyway" overrides this.
- **When a landing stopped halfway in the main checkout** (the card says so, and `flightdeck landing status`
  shows it), the files it wrote are untested code. Do not commit them and do not `git add -A`: Flight Deck refuses
  a swarm agent's commit that contains them, with a message that says to commit your own files only. A tab that is
  no part of a swarm is not refused, so take care there. Do what the card says for each file: move a copy of the
  branch's file to the Trash, take a staged new file out of the index with `git restore --staged -- <file>`, put
  back what main has with `git restore --source=HEAD --staged --worktree -- <files>`, and look first at a file that
  is neither main's nor the branch's. It also names a `.git/index.lock` that a dead git left. Only you remove that,
  when no git runs there. Nothing lands in that project until the files are as main has them.

## 7. Shared checkout

Several agent sessions edit this one checkout concurrently. Never `git stash`, `git checkout
.`, or revert blind — you will silently destroy another session's in-flight work. Check
`git status`/`git diff` and, if changes aren't yours, leave them alone.

In a project with separate branches, main can also move under you: a landing fast-forwards it in this checkout.
It never touches a file with uncommitted changes, it waits for them. So commit finished work soon, and name your
files. If Flight Deck asks you to commit a file because a branch waits for it, finish the change first.
