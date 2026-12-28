# AGENTS.md

Flight Deck — an orchestration-native macOS terminal (Swift/SwiftUI/AppKit) that reuses Ghostty
for terminal rendering and runs many coding agents across repos in a `session → project` sidebar.

**New here? Read [docs/HANDOFF.md](docs/HANDOFF.md) first**, then this file.

---

## Read before you act

Four things trip up every agent on this repo. The detail is in
**[docs/AGENT-OPERATIONS.md](docs/AGENT-OPERATIONS.md)**.

1. **You are probably running in a session of the app you are editing — but not inside its
   process.** Each tab is a detached `fd-abduco` daemon parented to launchd:
   `launchd → fd-abduco → shell → claude`. Quitting, killing or release-swapping Flight Deck
   does **not** kill your session; it keeps running and the relaunched app reattaches to it.
   What does kill it: `pkill`-style cleanup of `claude`/`fd-abduco` processes that matches
   your own.
2. **Never launch a bundle from `DerivedData/`.** Flight Deck has no argv parsing — even
   `--help` boots a *second full app instance*, spawning duplicate `claude --resume` processes
   that collide in Claude's pid-keyed name registry. Run only `/Applications/Flight Deck.app`.
   The duplicates **outlive the Debug app** — its daemons are detached — so a single stray
   launch leaves a second agent per session running until you reap it
   ([AGENT-OPERATIONS.md](docs/AGENT-OPERATIONS.md), "Quitting the Debug app does not undo a
   collision").
3. **Never `defaults delete dev.flightdeck.FlightDeck`.** Preferences live there. Sessions live
   in `~/Library/Application Support/Flight Deck/sessions.json`. Test isolation is the
   `-FlightDeckResetState YES` launch argument, not deletion.
4. **Don't loop `./scripts/smoke.sh`.** It runs on the dedicated UI-test Mac (`FD_UITEST_HOST`), not this one, so it no longer steals this Mac's screen; but that Mac is
   one machine shared by every session, held under a lock for ~4 min a run and throttled to one
   run per 120s. If it is unreachable the script fails and says so: it never falls back to this
   Mac. `FD_SMOKE_LOCAL=1` runs it here, where it seizes the foreground for minutes and captures
   the user's keystrokes as phantom test failures — only with the user's say-so.
   **To chase a flaky assertion, isolate it — never re-run the suite.** `UITests` is one giant
   test function of `runActivity` groups, so `-only-testing:` cannot target a behavior, and the
   statistics are against you: at a 20% failure rate, five clean whole-suite runs still pass by
   luck 33% of the time, so "5/5 green" is not evidence of a fix. Add a skipped-by-default hunt
   case that loops the suspect sequence inside ONE launch —
   `testPermissionBypassConfirmationUnderChurn` is the worked example: 20 samples in ~107s, 1.2%
   luck, versus ~23 min for the same power via the suite. Gate it on a **`TEST_RUNNER_`-prefixed**
   variable; `xcodebuild` forwards nothing else into the UI-test runner, and a bare one silently
   *skips* the case rather than failing.

Also: this checkout is **shared by concurrent sessions**. Never `git stash`, `git checkout .`,
or revert blind — check `git status` and leave changes that aren't yours alone.

## Commands

```bash
./scripts/build-libghostty.sh   # once, ~10 min — builds GhosttyKit.xcframework
./scripts/build-boringssl.sh    # once, BEFORE ANY BUILD — see below
./scripts/build.sh              # xcodegen generate + xcodebuild → Debug "Flight Deck.app"
./scripts/test-unit.sh          # the full gate: runs test-logic.sh here FIRST (fails if it fails), then the app-hosted
                                # suite on the UI-test Mac (opens windows; FD_TEST_LOCAL=1 for this Mac). With
                                # FD_TEST_FILTER it is your TDD loop and skips the logic lane (FD_SKIP_LOGIC=1 skips it too)
./scripts/test-logic.sh        # pure IntakeKit/FleetKit tests on THIS Mac: no app, no window, no remote lock
                                # (Tests/IntakeKitTests, Tests/FleetKitTests); exits non-zero on failure
                                # FD_TEST_FILTER=ClassA,ClassB/testX; use it first for model/wire/store logic
                                # a shared helper from Tests/FlightDeckTests must be listed in project.yml first
./scripts/test-adapters.sh      # re-derives the adapter capability matrix against live claude/codex, exits non-zero on drift; default tier `cheap` spends no tokens (see scripts/adapterprobe/README.md for `--tier full` — and its baseline note before assuming a red run is your bug)
./scripts/smoke.sh              # GUI UITest on the UI-test Mac, ends "SMOKE PASS" (see rule 4);
                                # result bundle + log copied back to DerivedData/smoke-remote/
./scripts/test-ui-flight-control.sh  # SwarmUITests on a stub br/am/agent fixture, run on the UI-test Mac via smoke-remote.sh — never loop it
FD_GUIDED_LIVE=1 FD_GUIDED_LIVE_SCRIPTED=1 ./scripts/test-ui-guided-live.sh  # the first run of a person who does not code, from "No" to a product: real app, real claude, scripted model, on the UI-test Mac (no cost). Without _SCRIPTED it spends real model turns: NEVER unasked, never looped
./scripts/test-menu-bar.sh      # the menu-bar gate: a SwiftUI app around the real Commands + AppKit menus + RootView, fails on any main-menu removal; no focus taken, safe here; also a lane of every full test-unit.sh

# Flake hunting — loops one suspect sequence 20x in a single launch (rule 4).
# The TEST_RUNNER_ prefix is mandatory; without it the case is silently SKIPPED. smoke-remote.sh
# writes every TEST_RUNNER_* into the xctestrun it ships, since ssh carries no environment.
TEST_RUNNER_FLIGHTDECK_FLAKE_HUNT=1 FLIGHTDECK_TEST_THROTTLE=0 ./scripts/smoke.sh

# Hosts (remote machines) — need Docker. See docs/BUILD.md "The host scripts".
./scripts/build-boringssl-linux.sh   # once per checkout: libcrypto.a for the Linux hostd's SPAKE2
./scripts/test-guidekit.sh           # Packages/GuideKit (guided mode's pure rules) on this Mac; test-logic.sh runs it first
./scripts/test-hostkit.sh            # Packages/HostKit on macOS, then in swift:6.3-noble
./scripts/test-hostd-linux.sh        # Packages/HostDaemonLinux's own tests, in a Linux container
./scripts/test-hostd-linux-interop.sh echo|pair|pair-wrong|serve|run   # Darwin <-> Linux hostd gates (run = delegated run); ONE at a time
./scripts/build-hostd-linux.sh       # release assets, BOTH arches, into build/hostd-release/ — before a Release build
./scripts/test-hostd-install.sh      # the pasted installer, end to end in ubuntu:24.04; ends INSTALL PASS
# (scripts/hostd-install.sh is the installer itself, not a command you run.)
./scripts/test-infra-presets.sh      # `tofu test` of the bundled cloud presets against mock providers (needs tofu, no Docker, no credentials); ends PRESETS PASS
# NEVER run unasked — creates a REAL machine in the user's cloud account and costs money. Refuses
# without FD_INFRA_LIVE=1; drives the installed app's `flightdeck`. See AGENT-OPERATIONS.md §3.
FD_INFRA_LIVE=1 ./scripts/test-infra-live.sh aws|gcp   # ends INFRA LIVE PASS
# Interop runs bind fixed ports 47410/47411 and share Packages/HostDaemonLinux/.build:
# never run two at once, and never alongside test-hostd-linux.sh. serve and run publish 47410,
# this Mac's own hostd port: turn Settings → Hosting off first.

FD_BR=/path/to/linux/br ./scripts/test-flight-control-linux.sh   # Flight Control without a Mac (Packages/FlightControlLinux):
                                # the app's own planning, swarm and landing tests in swift:6.3-noble, then a small project from
                                # an intent to main with scripted agents; ends FLIGHT CONTROL LINUX PASS. Needs Docker, no model, no
                                # tokens. FD_TEST_FILTER=ClassA,ClassB for some classes. Run it after touching IntakeKit or the
                                # Swarm/Landing/Lanes/Locks folders

./scripts/build-ios.sh          # builds FleetKitiOS + FlightDeckMobile + its test bundle — run after touching Sources/FleetKit or Sources/FlightDeckMobile
./scripts/test-ios.sh           # runs FlightDeckMobileTests on a simulator this script creates and deletes
FD_IOS_ONLY=ClassA,ClassB ./scripts/test-ios.sh   # only those FlightDeckMobileTests classes (RED/GREEN runs)
./scripts/deploy-phone.sh       # builds, installs and RELAUNCHES on a real device; --release for an optimised build, --no-build to install what is already there. The ONLY way to put a build on the phone: it repairs Wi-Fi discovery first (scripts/phone-proxy.sh) and fails loudly

# NOT hermetic — spawns real `codex` processes against your live ~/.codex, and one test
# runs a real model turn that costs real tokens. Never loop it; run it only when you
# have a specific reason to.
./scripts/test-codex-live.sh

# The OpenCode adapter AND OpenCode headless planning against a REAL `opencode` and a scripted
# model (scripts/opencodeprobe/fake_llm.py): no GPU, no tokens, and your own OpenCode config and
# data are never touched. Under a minute after the build; needs `opencode` >= 1.18.0 on PATH.
./scripts/test-opencode-live.sh

flightdeck ls                   # drive Flight Deck itself from a tab's own shell — see docs/HANDOFF.md
```

**`build-boringssl.sh` is a prerequisite for *every* target, not just the iOS ones.** The
name reads like it only matters for pairing, and the macOS app is where that costs you: `FleetKit`
links `BoringSSL.xcframework` (SPAKE2), so a checkout without it fails **both** the macOS Debug and
Release builds with `There is no XCFramework found at vendor/boringssl-artifacts/BoringSSL.xcframework`,
from a target whose name says nothing about pairing. `vendor/boringssl-artifacts/` is gitignored build
output and `vendor/boringssl` is a submodule, so a fresh clone — and any *worktree*, which gets its own
working directory — starts without it.

**If you build before the artifact exists, fix the artifact AND clear the build description.**
Xcode caches the resolution: once one build has failed this way, later builds keep reporting the
xcframework missing even after it is in place, and re-running `xcodegen generate` does not clear it.
`rm -rf DerivedData/Build/Intermediates.noindex/XCBuildData` does.

`test-ios.sh` is `xcodebuild test` rather than `test-unit.sh`'s hand-rolled loader, because the
thing that script routes around (an AppKit host cannot be launched without a GUI login session)
is macOS-only. It builds and boots its **own throwaway simulator** every run: the suite installs
the app onto its destination, so pointing it at a device you have a build on would overwrite it.

Every `xcodebuild` needs `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` and
`-derivedDataPath DerivedData` (the scripts handle both). Never `sudo xcode-select`.
Releases go through `scripts/swap-release.sh`, run detached — see
[docs/AGENT-OPERATIONS.md §2](docs/AGENT-OPERATIONS.md).

## Layout

| Path | What |
|---|---|
| `Sources/FlightDeck/` | The app. `SessionStore` is the single source of truth (`@MainActor`). |
| `Sources/FlightDeck/Agents/` | The `AgentAdapter` protocol and its conformers — `ClaudeAdapter`, `CodexAdapter`, `GrokAdapter`, `GeminiAdapter` and `OpenCodeAdapter` (each under `Agents/<Name>/` except claude's) — identity, the text/dialog/rename channels, `AgentSearchCorpus`, `promptResponder`, and `AgentForwardCompatibility` (keeps `sessions.json`/`preferences.v1` readable by older builds). |
| `Sources/FlightDeck/GhosttyEmbed/` | **Adapt-copied Ghostty** (MIT, provenance-marked). Vendored-ish — prefer re-pulling upstream to hand-editing. |
| `Sources/FlightDeck/BugReport/` | Reports about Flight Deck itself. `BugReportDesk` (agents' drafts, limits on asking), `BugReportSheetModel` (**the only type that sends, and only on a press of Send**), the sheet and the sidebar notice; `BugReportCollector` (what is gathered), the field allow-lists (`BugReportShape`), the redactor and the sender, chosen in `BugReportWiring`. See ARCHITECTURE.md, "Bug reports"; the wire contract is `services/bug-report/README.md`. |
| `Sources/FlightDeck/Bookmarks/` | Bookmarked documents: `BookmarkService` (the list, `bookmarks.json`), `BookmarkScanner`/`BookmarkTurn` (which replies hand a file to the person), `BookmarkRules`, `BookmarkVault` (kept copies), the list, reader and Settings pane. See ARCHITECTURE.md, "Bookmarks". |
| `Sources/FlightDeck/Preferences/` | Pure flag catalog/parser/serializer/merge + SwiftUI shell. |
| `Sources/FleetKit/` | Wire types, event fold, pairing payload, and both socket halves — plus both platforms' pairing stores. Swift 6, `Foundation`, `Network`, and `Security` only — compiled for iOS too, which is what enforces that. |
| `Sources/FlightDeck/Fleet/` | The desktop side: projection, replicator, arming window, and the service that binds the store to the socket. |
| `Packages/HostKit/` | The host's brain, Foundation-only Swift 6, no Network/Security/CryptoKit so it builds on Linux: the host wire (`hello`, `host.info`), `HostServerCore`, `ControllerStore` (`controllers.json`, 0600), `HostInfoProbe`, `PairingWindow`, and the admin socket. Tested by `scripts/test-hostkit.sh`. |
| `Packages/FlightControlLinux/` | `fd-factory`: planning, task graph, swarm and landing on a Linux server, for workers that take jobs from a mailbox. It symlinks into `Sources/IntakeKit` and `Sources/FlightDeck/FlightControl/`, so an AppKit import there needs `#if canImport(AppKit)`. **Never in the Xcode project.** See ARCHITECTURE.md, "Flight Control on Linux". |
| `Packages/HostDaemonLinux/` | The Linux `flightdeck-hostd`: SwiftNIO + swift-nio-ssl transport, the SPAKE2 pairing responder, `main.swift` (`serve`, `pair`, `status`, `revoke`). **Never in the Xcode project** — it is a standalone SwiftPM package built in Docker, so Xcode never sees NIO. |
| `Sources/HostDaemon/` | The macOS `flightdeck-hostd`: `DarwinHostServer` over `HostTransport`, and the LaunchAgent plist. Embedded in the app bundle. |
| `Sources/FlightDeck/Hosts/` | The controller side: `HostRegistry` (`hosts.json`), `HostSecretStore` (Keychain), `HostLink` (one live link per host), `HostService`, and the Hosting tab's `HostAdminClient`. |
| `Sources/FlightDeck/Delegation/` | Delegated execution, the app half: `DelegationService` (every `delegate.*`/`recipe.*` request, runs owned per tab; its seams are the protocols at the top of the file), `RunRegistry` (`delegation.json`), `PortForwarder`, `RouteShims`, `DelegationBootstrap` (shims in each tab's launch environment, built before the store), and `Live/` (the real seam conformers, built by `DelegationServiceFactory.live`). See ARCHITECTURE.md, "Delegated execution". |
| `Packages/GuideKit/` | The pure rules of guided mode (Foundation and CryptoKit only, so hooks start fast): the project's `.guide/` locator, `GuideContext` from the tab's environment, the direction brief's state (absent, draft, confirmed, stale), the `DecisionLog`, `TurnJudge`, the gate's policy (`CommandPolicy` denies, `AutoApproval` approves files, never a command), the hook codecs and gates, and the `fd-guide` argument parser. Tested by `scripts/test-guidekit.sh` and the logic lane. |
| `Resources/GuidePlugin/` | The guide pack: a claude-plugin-shaped folder (`skills/new-project`, `guide-start`, `guide-explain`, `context/guided-start.md`, `hooks/`, `hooks.manifest.json`, `bin/fd-guide-hook`). Kept out of `ClaudePlugin/` so developer tabs never load it; every piece is gated on `FD_GUIDED`. Delivered per agent as ARCHITECTURE.md, "Guided mode", tables. |
| `Sources/FDGuide/` | `fd-guide`, a thin tool target over GuideKit, embedded at `Contents/MacOS/fd-guide` and linked into each guided tab's `PATH`. One JSON object out; exit 2 usage, 3 no project or brief. |
| `Sources/FlightDeck/Guide/` | Guided mode in the app: `GuideLaunch` (the tab's environment, claude and codex permission profiles, per-agent orientation), `GuidePluginLocation`, `CodexGuideHooks`, the first-run sheet, the brief confirm card, and `GuideGate`, Flight Deck's own gate (with `StoreGuideGateSeams`). Its approval shapes are `Agents/KnownTool.swift`. See ARCHITECTURE.md, "Guided mode". |
| `Packages/HostKit/Sources/HostKit/Delegation/` | Delegated execution, the shared and host half: the 1.1 wire (`DelegationWire.swift`, which tables every op and error code), `ChannelMux`, sync (`Snapshotter`, `BundleMaker`, `Workspace`, `ResultApplier`, `Submodules`, which pins and places submodules, and `Companions`/`CompanionPlacement`, which place `--include-repo` repos), `Runner` and `OutputSpool`, `ScreenLease`, `PortCheck`, `Preflight`, and the `delegate.toml` parser, writer and route matcher. Foundation-only like the rest of HostKit; the IOKit/CoreGraphics half is the `HostKitDarwin` target. |
| `Packages/HostKit/Sources/HostKit/Infra/` | Cloud infra hosts, the shared half: `InfraConfig` (`[infra.<name>]`), HostKit's own `Duration` (it shadows `Swift.Duration` — write `Swift.Duration` at a clash), `CostModel`/`BudgetSettings`, `EnrollmentPayload`, `IdleTracker`. |
| `Sources/FlightDeck/Infra/` | Cloud infra hosts, the app half: `InfraService` (the per-machine state machine, `infra.json`), `Reaper` (TTL, idle, budget, drift, failed-destroy retries), `ToolResolver`/`ToolPins` (tofu, aws, gcloud: `PATH` or a SHA-256-pinned managed copy), `TofuRunner`, `CloudInitRenderer`, `AWSAccount`/`GCPAccount` (incl. the orphan scan), `PriceCatalog`, `CostLedger`, `TailnetIntegration`. No test creates a cloud resource. See ARCHITECTURE.md, "Cloud infra hosts". |
| `Packages/FlightIndex/` | The machine-wide code index, a Rust crate (`fdindex`: daemon, MCP shim `fdindex mcp`, query CLI, `service` install). **Never in the Xcode project**; the app build runs `scripts/build-fdindex.sh` and embeds `Contents/MacOS/fdindex`. `flightdeck index …` (`Sources/FlightDeckCLI/IndexCommand.swift`) execs it. Tested in the package by `scripts/test.sh` (`cargo nextest run` when cargo-nextest is installed, else `cargo test`; plain `cargo test` works too). See ARCHITECTURE.md, "Index Service". |
| `Resources/Infra/presets/` | The bundled OpenTofu presets `aws-linux` and `gcp-linux`, with lock files and `tofu test` suites. A folder reference: never run `tofu` in place (a `.terraform/` would ship in the app) — `test-infra-presets.sh` tests copies. |
| `Resources/RouteShim/` | `flightdeck-route-shim.sh`, the one script every per-tab routing shim symlinks to. Bundled at `Contents/Resources/RouteShim/`; it finds this build's CLI through `FLIGHTDECK_CLI` or its own bundle before trusting `PATH`. |
| `Sources/FlightDeckMobile/` | The iOS companion app: pairing screen (QR scan or typed code), fleet list. **Keep it flat** — `build-ios.sh`'s type-check fallback globs `*.swift` only, so a subdirectory goes silently unchecked on a machine with no iOS platform. See `docs/MOBILE.md`. |
| `Tests/FlightDeckTests/` | Headless unit tests. `UITests/` drives the real app. |
| `Tests/FlightDeckMobileTests/` | The phone app's unit suite, hosted by `FlightDeckMobile` on the simulator. Logic only — SwiftUI layout, the caret and the camera are not reachable; those stay on `docs/MOBILE.md`'s checklists. |
| `project.yml` | Source of truth for the build; `.xcodeproj` is **generated** and git-ignored. |
| `vendor/ghostty` | Submodule pinned to v1.3.1. Pristine — never modify. |
| `vendor/boringssl` | Submodule pinned to tag `0.20250114.0`, for SPAKE2 (pairing). Pristine — never modify. `vendor/boringssl-artifacts/` is its git-ignored build output, not rebuilt by `build.sh` — run `build-boringssl.sh` yourself first, same as libghostty. |
| `rebuilds/`, `factory/judge/` | Old programs rebuilt by the swarm and held to the old one's answers: test benches, recorded visits, the judge, the rebuild itself. Nothing here is part of the app. Start at `rebuilds/README.md`. **Never open or decrypt `sessions/hidden.enc`** unless you are the keeper. |
| `docs/` | See below. |

Spine: `FlightDeckApp → RootWindow → RootView → TerminalPane → Ghostty.SurfaceView`.

## Conventions (short version)

Full detail: **[docs/CONVENTIONS.md](docs/CONVENTIONS.md)**.

- **Comments explain *why* and name the failure they prevent** — this is the house style. Audit
  stale comments repo-wide when behavior changes.
- Commits: `fix: stop the unread dot marking every session at launch` — lowercase, behavioral,
  imperative; body covers mechanism, evidence, and rejected alternatives; trailer
  `Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>`.
- TDD, and **confirm the test fails against the broken code** before fixing. Never weaken an
  assertion to go green.
- Keep logic pure and SwiftUI-free where possible; put seams behind protocols.
- `SWIFT_VERSION: "5.0"` is deliberate (vendored Ghostty isn't Swift-6 clean). Don't "fix" it.
- Non-trivial work: spec → plan → subagent-driven build, artifacts in `docs/superpowers/`.
- Update the affected doc in the same branch as the behavior change.

## Docs

| Doc | For |
|---|---|
| [docs/HANDOFF.md](docs/HANDOFF.md) | Current state, quickstart, locked decisions. **Start here.** |
| [docs/AGENT-OPERATIONS.md](docs/AGENT-OPERATIONS.md) | Release ritual, process/state hazards, worktrees, test discipline. |
| [docs/CONVENTIONS.md](docs/CONVENTIONS.md) | Code, comment, commit, and workflow conventions. |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | As-built structure, the Ghostty reuse boundary, runtime model. |
| [docs/BUILD.md](docs/BUILD.md) | Build/run/test from a fresh clone + troubleshooting. |
| [docs/TOOLING.md](docs/TOOLING.md) | Toolchain versions and the Zig/SDK linker workaround. |
| [docs/FOLLOWUPS.md](docs/FOLLOWUPS.md) | Known limitations, next fixes, and deliberate non-fixes. |
| [docs/superpowers/specs/](docs/superpowers/specs) · [plans/](docs/superpowers/plans) | Per-feature design specs and executed plans. |

## Known limitation

The libghostty build is **not reproducible on a clean host/CI**: Ghostty pins Zig 0.15.2, whose
Mach-O linker mis-parses the macOS 26.x SDK, so the build shims `xcrun` at a locally-present
`MacOSX15.4.sdk`. It fails fast with a clear error if that SDK is absent.
[TOOLING.md](docs/TOOLING.md) has the full root cause.
