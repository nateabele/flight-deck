# Flight Deck — Architecture (as built)

## Native peer messaging

`Sources/PeerKit` implements bounded NDJSON framing, private native registries,
verified Unix-socket sender identities, permission holds, durable inbox cursors,
and native receipt/idle controls. It is compiled into both the app and the small
`PeerHelper` executable (`Sources/PeerTool`, bundled as `flightdeck-peer`).
`PeerOutbox` sends without blocking the helper's one queue, and reports a message as sent only
when the receiving helper (`PeerSocket`) confirms on the same connection that it has it.

`Sources/FlightDeck/Peers` owns per-tab helpers, event-driven status updates,
operator approval sheets, discovery, and delivery through `SessionStore`'s existing
text adapters. It observes typed/expired prompt events only after their parent
fleet batch is queued, preventing a nested delivery from broadcasting newer
sequence numbers ahead of older ones. A queued message remains durable until typed.

`WirePeerRequest` and an unsequenced `ServerFrame.peer` carry local CLI/MCP requests
over the existing authenticated control socket; callers cannot supply another
tab's identity. `Sources/FlightDeckCLI/PeerCLI.swift` parses the CLI surface and
`Sources/FlightDeckTool/PeerToolEntry.swift` provides its real transport and optional
MCP stdio facade. Peer responses are not fleet state and never move resume cursors.

Claude's own native inbox remains authoritative. Non-Claude tabs publish genuine
PID-backed native peer endpoints, allowing native ListAgents/SendMessage to reach
them without modifying Claude. See [PEER-MESSAGING.md](PEER-MESSAGING.md) for the
operator contract, current compatibility evidence, footprint, and test commands.

This describes the code **as it exists today**. For the intended full design and the reasoning,
see the [design spec](superpowers/specs/2026-07-09-flight-deck-design.md); for what is still
unbuilt, see the last section here.

It began as a walking skeleton and is well past one: two agents behind a common adapter, a
preferences core, external tools, transcript history, and a fleet replicated to a phone that
runs on real hardware. Sections below are ordered roughly as that grew.

**If you are about to change something, there is probably a working document for it.**
This file says what the pieces *are*; those say how to change one without breaking what is
holding it up.

| Changing | Read |
|---|---|
| The phone's screens | [MOBILE-UI.md](MOBILE-UI.md), then [MOBILE.md](MOBILE.md)'s checklist |
| The wire, pairing, discovery | [NETWORKING.md](NETWORKING.md) |
| Anything, at runtime, on this machine | [AGENT-OPERATIONS.md](AGENT-OPERATIONS.md) |

## The spine

```
FlightDeckApp (@main SwiftUI App)
  ├─ SessionStore (source of truth)
  │   ├─ owns/retains → Ghostty.SurfaceView (per session)
  │   └─ weak ref    → GhosttyApp.shared (libghostty)
  └─ RootWindow (Scene / Window)
       └─ RootView (NavigationSplitView)
            └─ TerminalPane (NSViewRepresentable)
                 └─ hosts → Ghostty.SurfaceView (from SessionStore)
```

- **`FlightDeckApp.swift`** — `@main`, just declares the scene.
- **`RootWindow.swift`** — a `Window` (not a `WindowGroup` — that would claim ⌘N) rendering `RootView`.
- **`TerminalPane.swift`** — the SwiftUI↔AppKit bridge. It hosts whichever surface `SessionStore` has selected: `updateNSView` detaches any surface that isn't the current selection (the Store keeps it retained, so its shell keeps running off-screen) and re-parents the selected one into a `TerminalHostView` rather than recreating it, so tab switching doesn't restart the shell. `TerminalHostView` is an `NSView` subclass that forwards frame changes to `Ghostty.SurfaceView.sizeDidChange(_:)`, which is what makes the terminal grid reflow on resize.
- **`ShellResolver.swift`** — pure helper: `SHELL` env → `/bin/zsh` fallback. TDD'd (`Tests/FlightDeckTests`).

## The reuse boundary: `Sources/FlightDeck/GhosttyEmbed/`

This directory is the crux of the "reuse Ghostty" approach. Ghostty's Swift `SurfaceView`
module could **not** be reused by reference — it hard-references app-shell types
(`AppDelegate`, `BaseTerminalController`, `TerminalWindow`, `SplitTree`, `SecureInputOverlay`,
`QuickTerminal`) that transitively pull in ~82 files (essentially all of Ghostty's macOS app).

So the surface was **adapt-copied**: copied into `GhosttyEmbed/` as **Flight-Deck-owned, editable**
files and decoupled from the app shell.

| Kind | Files | Notes |
|---|---|---|
| **Adapted-copied, verbatim** | `SurfaceView_AppKit.swift` (2.2k lines), `Ghostty.Input.swift` (1.3k), `Ghostty.Surface.swift`, `Ghostty.Action.swift`, `Ghostty.Event.swift`, `Ghostty.Error.swift`, `Ghostty.Inspector.swift`, `Ghostty.Shell.swift`, `GhosttyPackage.swift`, `SecureInput.swift`, `NSEvent+Extension.swift`, `Helpers/**`, the `ObjCExceptionCatcher`/`VibrantLayer` ObjC pairs | Each carries `// Adapted from ghostty v1.3.1: <path>` (Ghostty is MIT). Byte-identical to vendor modulo the provenance header. **Treat as vendored-ish**: prefer re-pulling from upstream over hand-editing, except for deliberate decoupling. |
| **Adapted-copied, edited (decoupling)** | mostly `SurfaceView_AppKit.swift`; also `GhosttyPackage.swift` | Dropped: session-restoration/`Codable`, focus-follows-mouse, app-menu key forwarding, "Change Tab Title", `DerivedConfig` reduced to defaults, the `SplitTree` extension. `AppDelegate.logger` → `Ghostty.logger`. |
| **Hand-extracted** | `SurfaceConfiguration.swift` | `SurfaceConfiguration` / `SearchState` / `moveFocus` lifted out of Ghostty's dropped SwiftUI wrapper. |
| **Hand-written (Flight Deck's own)** | `GhosttyApp.swift` (~100 lines) | Replaces Ghostty's app-coupled 2.2k-line `Ghostty.App.swift`. Does only what the surface needs: `ghostty_init` (process-once), `ghostty_config_new`+load+finalize (guarded), `ghostty_app_new` with runtime callbacks, `tick()`, and a `makeSurfaceView` factory. `deinit` frees app+config. |

Net: **~97% of `GhosttyEmbed/` is reused Ghostty code**; the Flight-Deck-authored delta is the ~100-line wrapper plus the decoupling edits.

## Linkage & build config (`project.yml`, XcodeGen)

- **`GhosttyKit.xcframework`** (the built `libghostty`, a static-lib xcframework) is linked via `dependencies: [{ framework: vendor/ghostty-artifacts/GhosttyKit.xcframework, embed: false }]`. The reused Swift files `import GhosttyKit`. **Not** a raw `-lghostty` + header-search-path setup.
- **`SWIFT_VERSION: "5.0"` on the app target only** (Swift 5 language mode under the Swift 6.3 compiler) — required so the vendored Ghostty code compiles without Swift-6 strict-concurrency breakage. Deliberate; see FOLLOWUPS. Everything added since is Swift 6: `FleetKit`, its iOS twin, `FlightDeckMobile` and the test targets all set `SWIFT_VERSION: "6.0"`, which is why FleetKit's queue-confined classes carry explicit `@unchecked Sendable` conformances rather than inheriting a laxer default.
- **`OTHER_LDFLAGS: -lstdc++`** — `libghostty` statically bundles C++ (glslang); matches Ghostty's own project.
- **`SWIFT_OBJC_BRIDGING_HEADER: Sources/FlightDeck/BridgingHeader.h`** — imports the two owned ObjC headers (`ObjCExceptionCatcher.h`, `VibrantLayer.h`), which transitively expose Foundation/QuartzCore target-wide (Ghostty relies on this implicit-Foundation trick). `HEADER_SEARCH_PATHS` points at `GhosttyEmbed/`.
- **Entitlements** (`FlightDeck.entitlements`) are the non-sandboxed subset (no `app-sandbox`, `disable-library-validation` on) — required to link a non-notarized static `libghostty`.
- The `.xcodeproj` is **generated** by XcodeGen from `project.yml` and is git-ignored.

## Runtime model

- **Environment before `ghostty_init`:** `ghostty_init` starts a `sentry-init` thread that walks
  `environ` without libc's lock, then sets LANG/LANGUAGE on the calling thread when LANG is
  missing — which it is for every launchd-started app. That `setenv` frees `environ` under the
  walk (a SIGSEGV in `posix.getenv`). `LaunchLocale` makes the same changes first — at the top of
  `FlightDeckApp.init` and again inside `GhosttyApp`'s one-time init, before `ghostty_init` — so
  libghostty's `ensureLocale` finds nothing to set. Flight Deck itself must never `setenv` once
  libghostty is up: its renderer and IO threads read the environment the same way.
- **Tick loop:** `libghostty` only advances when `ghostty_app_tick` is called. `GhosttyApp`'s `wakeup` callback does `DispatchQueue.main.async { tick() }` (thread-safe), and `TerminalPane` kicks an initial tick so the first frame renders.
- **Retention:** one process-wide `GhosttyApp.shared`, held **weakly** by `SessionStore` (the store must not co-own a static that already owns itself for the life of the process). **This is the thing to change before multi-window/multi-session** — see the teardown-lifetime item in [FOLLOWUPS.md](FOLLOWUPS.md).
- **Light/dark appearance:** the terminal follows the system appearance. `GhosttyApp` loads
  `theme = light:…,dark:…` pointing at the bundled `GhosttyThemeLight.conf` /
  `GhosttyThemeDark.conf` (the dark one is libghostty's own default palette, so dark mode is
  unchanged). This loads after `GhosttyDefaults.conf` and before the user's Ghostty config, so
  the user's own `theme`/`background`/`palette` still wins. The paths have to be absolute
  because the bundle has no Ghostty resources directory, so the line is written to a throwaway
  file at launch. KVO on `NSApp.effectiveAppearance` calls `ghostty_app_set_color_scheme`
  (which seeds new surfaces) and `ghostty_surface_set_color_scheme` on every live surface
  (each surface keeps its own state, so setting only the app's re-themes nothing already
  open). libghostty answers each call with a soft `reload_config`, which `GhosttyApp.perform`
  handles by re-handing over the existing config. Hard reloads are still unhandled.
- **Shell launch:** the surface's PTY forks `ShellResolver.resolve()` in the session's `transcriptDirectory` — the same field the transcript watcher reads, not the project the row is filed under, so a restored `claude --resume` runs where its conversation actually lives (verified: `FlightDeck → /usr/bin/login → -/bin/zsh`). The two are equal until `claude` changes directory to somewhere the tab does not follow — a git worktree, a plain `cd`, or a resume into a conversation whose project is not open — since the transcript follows every reported cwd while the row is refiled only into an already-open project.
- **Surface sizing:** `TerminalPane`'s container is a `TerminalHostView`, an `NSView` subclass
  that forwards frame changes to `Ghostty.SurfaceView.sizeDidChange(_:)` — the call that
  reaches `ghostty_surface_set_size`. It exists because that method's upstream caller lives in
  the `SurfaceScrollView`/SwiftUI wrapper this app dropped during decoupling, so without the
  hook nothing calls it and the terminal never reflows. `updateNSView` reports the size on
  every update, not just on attach: re-parenting is how tab switching works, so a surface last
  shown at a different window size would otherwise carry a stale grid.

## Detached sessions

Each session's agent shell runs inside its own `fd-abduco` daemon rather than directly under
the surface's PTY — a separate process tree (`fd-abduco` `setsid`'s itself) that survives
Flight Deck quitting, crashing, or being replaced by `scripts/swap-release.sh`. This is what
makes those events invisible to a running `claude`/`codex`: the agent's own pid never changes.

- **`SessionDaemon`** (`Sources/FlightDeck/SessionDaemon.swift`) is a pure path calculator: a
  session id maps to a socket (`<directory>/<uuid>.sock`), a pidfile (that path + `.pid`), and
  a space-free symlink to the bundled binary — all rooted at `/tmp/flight-deck-<uid>`, chosen
  over an Application Support path so `sun_path`'s 104-byte cap always has room regardless of
  the login's home directory depth. The symlink exists because the real bundled binary
  (`.../Flight Deck.app/Contents/Resources/fd-abduco`) contains a space, which is fatal to
  ghostty's shell-command tokenizer.
- **`LaunchPlan`** decides attach-vs-cold-create from one bool: if `DaemonControlling.isLive`
  says the id's daemon already has a session, the launch command is `fd-abduco -a <sock>` and
  types nothing — the shell inside is already running whatever it was running, so a resumed
  `claude` or `codex resume` must not be re-typed into it. Otherwise the command is
  `fd-abduco -c <sock> <shell>` (cold-create) and the usual `typed` text (`claude --resume ...`,
  the "Keep going" auto-resume prompt, an empty string for a plain shell) is sent exactly as it
  was before this daemon existed. The distinction is agent-agnostic: Claude and Codex sessions
  go through the same `LaunchPlan.decide`, keyed only on their own daemon's liveness.
- **`PosixDaemonControl`** is the live `DaemonControlling`: `isLive` probes the `AF_UNIX`
  socket directly (ground truth a pidfile alone can't give — a crashed daemon can leave a
  stale socket, or a stale pidfile naming a recycled pid), and `terminate` is `SIGTERM`, poll
  for up to ~1s, `SIGKILL` if it didn't listen, then unconditionally unlink the socket and
  pidfile. `SessionStore` owns one `SessionDaemon` and one `DaemonControlling`; the latter now
  always derives from the former (`PosixDaemonControl(daemon: daemon)`) so a caller can't
  inject one without the other and end up probing the wrong socket path.
- **Lifecycle:** a daemon is created on first cold launch, reused on every subsequent attach,
  and left running across app quit — `reapAllForQuit` deliberately never calls
  `daemonControl.terminate`. It's torn down in exactly two places: closing its tab
  (`closeSession`, after the client's own process tree is reaped), and `restore()`'s
  `reconcileDaemons`, which kills any daemon whose socket survived on disk but whose session
  didn't come back on this launch (a crash, a hand-edited `sessions.json`, or a
  pre-this-feature snapshot). A daemon left by a hard crash mid-run is not reaped at all until
  the next launch reaches that point — it just sits there, reattachable, until then.
- **Scope:** `fd-abduco` sits below `AgentRuntime`/`ShellResolver` and knows nothing about
  Claude or Codex — it detaches a shell command, not an agent. Surviving a Mac reboot is out
  of scope (daemons live in `/tmp`, which does not survive one); cold-resume remains the
  post-reboot path. See [FOLLOWUPS.md](FOLLOWUPS.md) for carried-forward hardening
  (nested-binary code-signing validation) and the debug/release socket-directory sharing
  caveat.
- **A reattach replay never holds input.** The daemon queues what it sends each client and
  flushes on writability, so keystrokes typed while a slow surface is still drawing the replay
  reach the agent at once. The attach client queues its input the same way and always reads,
  so it cannot deadlock against a daemon that is still sending (`vendor/fd-abduco/PROVENANCE.md`,
  2026-11-14). The screen a reader sees during a replay is the replay, not the agent's present
  state.

## Hosts (`HostKit` / `HostDaemon` / `HostDaemonLinux` / `Sources/FlightDeck/Hosts/`)

Sub-project A of [the remote-hosts spec](superpowers/specs/2026-10-03-remote-hosts-delegation-design.md):
pair other machines (a Mac or a Linux box) to this Flight Deck and keep an authenticated link to each.
It stops at `flightdeck host ls` and `flightdeck host info <name>`; syncing a workspace and running
commands on a host are sub-project C. Plan: [the host-foundation plan](superpowers/plans/2026-10-04-host-foundation.md).

**The split, and why Xcode never sees NIO.** The Linux hostd needs a server stack Apple's
frameworks do not give it (SwiftNIO, swift-nio-ssl, swift-nio-websocket), and putting those in
the Xcode project would pull them, and a second BoringSSL, into the app. So the code is split
three ways, by what each side can link:

| Piece | Compiles on | Holds |
|---|---|---|
| `Packages/HostKit` | macOS and Linux | Everything that is not transport: the host wire, `HostServerCore` (answers `hello`/`host.info`, owns peers by slot), `ControllerStore`, `HostInfoProbe`, `PairingWindow`, the admin socket, and `HostEndpoints` (the `getifaddrs` walk and the address ranking the phone's `LocalEndpoints` and both hostds share). Foundation only. |
| `Packages/HostKit` target `HostKitDarwin` | macOS (an empty module on Linux) | The macOS host's IOKit power assertions and CoreGraphics console/lock checks for screen runs. Its own target so HostKit proper stays Foundation-only; every source is wrapped in `#if os(macOS)`. Linked into `HostDaemon`. |
| `Sources/HostDaemon` | macOS | `DarwinHostServer`: `HostTransport` (Network.framework TLS-PSK + WebSocket) feeding `HostServerCore`. Built as the helper app `Flight Deck Host.app` (`dev.flightdeck.hostd`, `LSUIElement`, executable `flightdeck-hostd`), embedded at `Flight Deck.app/Contents/Library/LoginItems/` and registered as a LaunchAgent whose `BundleProgram` names it. Its own bundle because hostd runs an `NSApplication` for the screen panel: as a bare tool in `Contents/MacOS` it checked in with LaunchServices as `dev.flightdeck.FlightDeck`, and every later launch of the app only activated hostd. `HostDaemonBundleLayoutTests` pins the layout in the built app. |
| `Packages/HostDaemonLinux` | Linux | The same wiring on SwiftNIO (`PSKWebSocketServer`), the SPAKE2 responder (`NIOPairingResponder`), the CLI. A standalone SwiftPM package, built only in Docker. |

`HostKit` is also a `FlightDeckTests` dependency, so the core is tested on macOS and again in a Linux
container. FleetKit's pairing files (`PairingChannel`, `PairingSecrets`, `PairingCode`,
`FleetDeviceKey`, `PairingFrames`, `PairingProfile`, `SPAKE2Session`) are symlinked into the Linux package as `PairingCore`, so the
SPAKE2 transcript is one source file compiled twice, not two copies that could drift into a
"wrong code" failure.

**The two gates.** Both were run against a real Linux container before any other Linux work
(`scripts/test-hostd-linux-interop.sh`):

- **Gate 1, transport.** Failed as first written: swift-nio-ssl's BoringSSL has no
  `TLS_PSK_WITH_AES_128_GCM_SHA256` (0x00A8), the phone link's suite. Its PSK suites are 0x008C,
  0x008D, 0xC035, 0xC036 and 0xCCAC; Darwin's default offer is 0x00A8/A9/AF/AE, so the handshake
  died with `NO_SHARED_CIPHER`. The maintainer's ruling: **host connections and host pairing use 0xCCAC
  (`ECDHE-PSK-CHACHA20-POLY1305`) over TLS 1.2; the phone keeps 0x00A8.** Result: Darwin
  negotiated 0xCCAC against swift-nio-ssl, a handshake plus echo round trip took 13 ms (from the
  task report, not rerun), a wrong key is refused. Darwin can only *append* suites, so a Mac host listener would still accept
  0x00A8 from a client that offered it; the suite is pinned on the Linux end and preferred on
  Darwin (`HostTransport`, `FleetTLS.hostSuites`). Never pin a TLS 1.3 minimum: Darwin's PSK
  silently breaks.
- **Gate 2, pairing.** A Darwin `PairingInitiator(profile: .host)` completes the SPAKE2 exchange
  with the Linux `NIOPairingResponder`, both using the pinned `vendor/boringssl`; three wrong
  codes exhaust the window and the Linux process exits 1.

**Pairing profiles and domain separation.** `PairingProfile` (`Sources/FleetKit/Pairing/`) carries
what a pairing run must agree on: Bonjour type, the SPAKE2 identity names, and the TLS suites.
`.phone` is the shipped constants (`_flightdeck-pair._tcp`, 0x00A8); `.host` is `_fd-host-pair._tcp`,
`flightdeck-controller`/`flightdeck-host`, 0xCCAC. Different names reach the SPAKE2 transcript, so a
host code cannot be confirmed by a phone listener and the reverse (`testHostInitiatorFailsAgainstPhoneListener`):
a code read off the wrong screen fails as a wrong code, not as a successful pairing to the wrong kind
of peer. The pairing frames are `@_spi(HostPairing)` because the Linux module needs to build them and
the app must not.

**Ports and Bonjour.** The host connection is **47410**. Pairing runs on its own listener, open
only while a window is armed (2 minutes, 3 attempts): **47411** on both. A Mac hostd retries
47411 for about a second (its own previous window's listener releases the port asynchronously),
then falls back to an ephemeral port and reports it in the admin `armed` reply's optional
`pairingPort`, so the Hosting tab can show it. A fixed port is what lets a controller pair by
typed address where Bonjour cannot reach (a tailnet). Types: `_fd-host._tcp` (a hostd, for the controller's `HostLink`) and
`_fd-host-pair._tcp` (a window is open, so its presence *is* the "pairable now" signal). Both are
under the 15-character label limit. On Linux, avahi's `avahi-publish` is used if it is installed;
without it nothing is advertised and the user types the address.

**The admin socket's trust model.** `<state root>/admin.sock` is how the Hosting tab and
`flightdeck-hostd pair|status|controllers|revoke|enroll` drive a *running* hostd (arm, list, revoke, enroll).
On a Linux host, `flightdeck-hostd controllers` (`--json` for JSON) prints each paired controller's
slot, name and pairing time; the slot is what `flightdeck-hostd revoke SLOT` takes. A cloud machine
pairs with no code: its user-data writes a one-time `EnrollmentPayload` file (the controller's slot,
secret and idle threshold, valid 30 minutes) and `flightdeck-hostd enroll --file PATH` hands it to
the running `serve` as the admin socket's `enroll` request, because `serve` reads
`controllers.json` only at start; the file is deleted once enrolled or expired (one issued in "the
future" means the VM clock is behind, and is re-checked for 2 minutes, then kept), a reused slot is
refused even after its controller is revoked (redeemed slots are recorded in
`<state root>/enrollments-spent.json`, `0600`, pruned once their payload is past 30 minutes; an
unreadable list refuses every enrollment rather than guess), and the threshold is kept in `<state root>/idle.json` (the Mac hostd refuses `enroll`;
`hostd-install.sh --no-pair` installs without arming a code for that path). The boundary is
the filesystem: a `0600` unix socket in a directory the user owns and that is not group- or
other-writable, checked before bind. It is not authenticated beyond that, so anything running as the
same user can arm a window, which is already equivalent to that user's other powers. A new hostd
never takes over a live admin socket and never unlinks its successor's.

**Keep awake while plugged in** (`KeepAwakeHolder`, `HostingSettings`, `IOKitPowerSource`). A
macOS-host setting, off by default, in Settings → Hosting. When on and the Mac is on AC, the hostd
holds a `PreventUserIdleSystemSleep` and a `PreventUserIdleDisplaySleep` assertion, both named
"Flight Deck hosting: keep awake while plugged in" in `pmset -g assertions`, so neither idle display
sleep nor the screen saver starts and a "require password" lock never follows. That lock is what
fails XCUITest ("Running Background") on a UI-test host. It lets go on battery (or a UPS, or an
unreadable source), takes them back on AC (`IOPSNotificationCreateRunLoopSource` on the main run
loop), and releases on SIGTERM; IOKit drops a dead process's assertions anyway. It lives in the
hostd, not the app, so it holds while Flight Deck is not running. The setting is
`<state root>/hosting.json`, read at launch and written by the admin requests `keepAwake` /
`setKeepAwake` (save first, apply only if the save worked). It writes no system setting and cannot
undo a manual lock. A Linux hostd answers both requests `failed`: it has no display session to keep.

**Where secrets live.** Controller side: `hosts.json` (Application Support, never `sessions.json`)
holds names and addresses; each host's PSK is a Keychain item (`dev.flightdeck.host`). Host side: the
controllers' PSKs are in `controllers.json`, mode `0600` in a `0700` state root, on both platforms
(Mac: `~/Library/Application Support/Flight Deck Host`; Linux: `$XDG_DATA_HOME/flightdeck-hostd`
or `~/.local/share/flightdeck-hostd`). A pairing is one slot per controller; revoking closes that
controller's live connection within a second and refuses its next connect.

**Reading the keys at launch.** `HostService.start()` reads each host's PSK on its own GCD thread
and opens that host's link as soon as its read returns. A read can block for as long as a Keychain
prompt stays unanswered: the items are in the legacy login keychain, whose ACL trusts the signing
identity that created them, so a build signed by a different identity (or team) prompts. After
`HostService.keyReadPatience` (3 s) the host shows `.keyUnavailable("waiting for Keychain access:
…")`. A failed read (prompt denied, keychain locked) is retried after 5, 15, 30, 60, 120 and then
every 300 s, never given up; only a *missing* item is final (`.refused`, re-pair). `host ls`
reports `.keyUnavailable` as status `offline` with the reason in `detail`.

**Placement, and the open question.** The macOS hostd is a LaunchAgent, so it runs in the GUI login
session (it stops at logout, which the Hosting tab says). That placement is the spec's bet for
sub-project C: XCTest UI runs need a GUI session. **That bet (probe P3) is unverified** until C
runs a UI suite from a hostd. The `SMAppService` registration itself is unverified live too: the
tests drive a fake agent, and no agent has registered the real one from an installed build. Linux
is a systemd *user* unit with linger enabled — **unverified live**: the installer is tested only
against stub `systemctl`/`loginctl`, never on a real systemd host, so "survives logout" is the
design, not an observation.

**Controller link.** `HostLink` races every stored endpoint plus any Bonjour result in parallel; the
first `helloAck` wins. It pings every 15 s and drops after three unanswered pings, backs off 1, 2, 4,
8, 16 then 30 s, and an `NWPathMonitor` change resets the backoff. Each connection runs on its own
serial queue, where text frames are decoded; frames, binary messages and state changes reach the
main actor in socket order, one message in flight, and what arrived before a close is delivered
before it (`NetworkHostConnection`).

**Reaching a host off the LAN (Tailscale).** The controller can only learn the address that
answered, and a host paired over Bonjour answers on its LAN address, so on its own a controller
would never hold the host's tailnet address and would lose the host the moment the laptop left the
room. So **hosts report their own addresses**: `helloAck` carries an optional `endpoints` list
(`host:port`, IPv6 bracketed; omitted when empty, and absent decodes to `[]`, so older hosts and
controllers interoperate). The macOS hostd fills it from the app's own `LocalEndpoints` ranking (the
file is compiled into the hostd target too), the Linux hostd from a `getifaddrs` walk with no primary
interface; both drop loopback and link-local, rank a Tailscale (CGNAT `100.64/10`) tunnel first, and
cap the list at four (`HostEndpoints.advertised`). On each win the controller merges the address
that answered, the advertised list and what it had stored (`HostLink.mergedEndpoints`), keeps at most
four (`HostRecord.maxEndpoints`, not the phone's QR-bound two) with a LAN and a tailnet address both
kept when both exist, and persists that in `hosts.json`. The next race dials them all, so a laptop
that moves from Wi-Fi to Tailscale reaches the host through the tailnet address it learned while
still on the LAN. The spec's "Bonjour, then last-known, then Tailscale" is therefore a race of all
three, not a sequence. Unverified live: the unit tests drive a scripted network
(`testAdvertisedTailnetAddressReachesTheHostOnceTheLANOneGoesStale`); the real Wi-Fi-to-Tailscale
move is on the maintainer's GUI checklist. A major-version mismatch is refused with "Update Flight Deck on
<name>". The Mac's own control socket answers `host.list` and `host.info` for the CLI
(`HostProjection`), and the phone's connector ignores those replies.

**Delegated execution's contract (protocol 1.1, task C0 of sub-project C).** The host wire's
ops, replies, `event` frame and channel-frame layout are in
`Packages/HostKit/Sources/HostKit/Delegation/` (`DelegationWire.swift` has the table, and the A5
error codes), beside the sync, run, service and config types. `HostRequest`/`HostReply` forward
every op but `host.info` there. The CLI's half is `FleetRequest.delegate(DelegateRequest)` and its
`ServerFrame` replies, tabled in `Sources/FleetKit/DelegationControlWire.swift`. What runs on top
of it is the next section.

## Delegated execution (sub-project C)

A tab runs a command on a paired host as if it ran locally: `flightdeck run --on mini -- xcodebuild
test` syncs the tab's uncommitted worktree, runs the command there, streams its output, and exits
with its code. Spec: [§4–§9 of the remote-hosts spec](superpowers/specs/2026-10-03-remote-hosts-delegation-design.md);
plan: [the delegated-execution plan](superpowers/plans/2026-10-05-delegated-execution.md); the
live probes: [DELEGATION-PROBES.md](DELEGATION-PROBES.md).

**The path of one `run`.**

1. **CLI** (`Sources/FlightDeckCLI/Delegate*.swift`). `flightdeck run|exec|up|…` parses its verb
   (`DelegateArguments`), sends one `delegate.*` request over the tab's control socket, and prints
   the stream that comes back (`DelegateCommands`): output raw to its own stdout/stderr, then the
   exit status. A session shell never dials a host.
2. **App** (`Sources/FlightDeck/Delegation/DelegationService.swift`). `FleetService` hands every
   `delegate.*`/`recipe.*` request to `DelegationService`, which owns runs per tab. It resolves the
   worktree, recipe and host; runs the preflight; snapshots and pushes the worktree; starts the run;
   relays its events to every CLI watching; and fetches the result when it ends. Everything that
   touches git, a socket or a host is behind a protocol at the top of that file (`HostLinking`,
   `DelegationHostDirectory`, `Preflighting`, `ResultApplying`, `DelegateConfigLoading`,
   `WorktreeLocating`), so the whole flow runs in `DelegationServiceTests` against fakes. The real
   conformers are in `Delegation/Live/`, built by `DelegationServiceFactory.live(hostService:)`.
3. **Link** (`Sources/FlightDeck/Hosts/HostLink.swift`, `HostLinkChannels.swift`). One TLS-PSK
   WebSocket per host carries JSON requests and, as binary messages, `ChannelMux` frames: numbered
   byte channels with credit flow control (`ChannelMux.swift`; the rules are in
   `ChannelProtocols.swift`'s header). The controller opens every channel; a request names it.
4. **Host** (`Packages/HostKit/Sources/HostKit/Delegation/`). The hostd's router answers each op
   off the connection's serial receive path (`DelegationHost`: one task per request, and
   `host.info` answered off it too), because `sync.push` waits on channel bytes that arrive on
   that same connection. Each connection gets its mux at hello and loses it at close. `Workspace` holds the object store and checkouts (and evicts idle ones, below), `Runner` spawns
   and spools, `ScreenLease` serialises screen runs, `PortCheck` names a port's holder. Both hostds
   (`Sources/HostDaemon`, `Packages/HostDaemonLinux`) wire the same HostKit code.

**Sync is git, and never touches the user's repo state** (`Snapshotter`, `BundleMaker`,
`Workspace`). A snapshot is `git add -A` plus each declared `include` into a temporary index seeded
from `HEAD`, committed as a child of `HEAD`; the index, stash, reflog and branches are untouched.
The last five are kept under `refs/flightdeck/snapshots/<host>/<n>` so `gc` cannot prune them. The
host says which tips it holds; the controller sends a bundle of only what is missing. On the host,
`<state root>/workspaces/<controller slot>/<repo root commit>/` holds a bare `store.git` and a pool of
checkouts (two per worktree by default), each a `git worktree` named after the local worktree so
`docker compose` project names match. An apply is `checkout --force --detach` then `clean -fd`
(never `-x`), so ignored build output survives and builds stay incremental; the tree hash is checked
before anything runs. Refused up front: LFS repos (`lfs_unsupported`) and git older than 2.40
(`git_too_old`).

**Checkout lanes and the reaper.** A worktree keeps up to 10 checkouts per host (`Workspace.Limits`;
a host sets `FLIGHTDECK_MAX_CHECKOUTS`, `FLIGHTDECK_CHECKOUT_IDLE_MINUTES` and
`FLIGHTDECK_SNAPSHOT_TTL_HOURS` in hostd's environment, a recipe's `pool` overrides the maximum for
one worktree). `flightdeck run --lane N` (`RunSpec.lane`) pins a run to checkout `<wt-key>-N`: held
alone (no sharing of a same-snapshot slot, in either direction), waiting for that lane only while it
is busy, refused (`invalid_lane`) at or past the maximum. `reapIdle` runs every five minutes from
`DelegationHost.standard` (`gc`, with the same reaping first, every hour): it deletes checkouts idle
past `checkoutIdleTTL` (30 minutes), then a whole repo directory (store, snapshots, results) with no
checkout left and no sync or lease for `snapshotTTL` (24 hours; stamped in `<repo>/.fd-last-used`).
A leased checkout, and a repo holding one, is never reaped.

**Checkout retention** (`Workspace.gc`, run hourly by `DelegationHost.standard`; the idle pass also
runs every five minutes as `reapIdle`). Checkouts are the host's real disk cost: each slot carries its build output, and one
per worktree accumulates, for worktrees the host cannot know are gone. A jeeves hostd filled its
disk with 60 GB of them, because nothing but `host prune` ever deleted one. Each lease and each
release now stamps `checkouts/<wt-key>-<slot>/.fd-last-used` with the time (never the directory's
mtime, which builds keep bumping). gc then:
1. deletes every slot whose marker is older than `checkoutIdleTTL` (a `Workspace` init parameter,
   30 minutes by default; was 3 days), and
2. if free space on the state root's volume is below `max(15%, 10 GiB)`, deletes unleased slots
   oldest first by marker until it is back above (`Workspace.volumeSpace`: `statvfs` on Linux, the
   volume resource keys on macOS, Foundation only).

A deletion is `prune`'s: the slot directory, then `git worktree prune` in the store, which stays,
so the next run there rebuilds the slot as a delta. A leased slot is never deleted. The check is
made under the pool lock that `checkout` and `release` take, and an unleased slot is reserved
in the same hold (gc becomes its holder, not `ready`), so a run that starts mid-gc takes another
slot or waits rather than lose its tree. A slot from before markers existed falls back once to
its last apply (its worktree index's mtime), then to the directory's mtime, and that time is
written into a new marker. gc evicts before it touches git, and one store's failure no longer
stops the rest: on a full disk git's own steps fail with ENOSPC, and they used to abort gc before
anything was freed. Submodule caches are not part of retention (FOLLOWUPS).

Every delete of a checkout tree (an apply's rebuild of a broken slot, gc, `prune`, a submodule
worktree replaced) goes through `FileManager.removeTree`. A run's output can hold read-only
directories (a 0555 bundle cache with 0444 files, Go's module cache), and deleting a directory's
entries needs write permission on that directory. A plain recursive delete removed `.git` and part
of the tree, then failed; the failure was swallowed, and every later run on that slot failed in
`git worktree add` with "already exists" (exit 128). That failed 8+ runs in a row on jeeves on
2026-11-08. `removeTree` retries once after giving the owner `rwx` on every directory in the tree
(symlinks not followed). The rebuild's delete now throws if the tree still will not go, so the run
reports the real cause instead of git's "already exists".

`host ls --disk` (`Workspace.usage`) stats every file of every checkout, and the controller waits
up to an hour for it (`LiveHostLink.bulkReplyTimeout`). On the full jeeves disk that walk ran for
minutes. It now runs on a global queue, one per controller at a time (asking again joins it), and
`usage` answers within `usageBudget` (10 s): the walk's rows if it finished, otherwise the last
finished walk's, otherwise every row at what has been counted so far. `host info` is not this
path: `HostInfoProbe` reads free space with one `statvfs`, and the controller caps the request at
`HostLink.requestTimeout` (10 s).

**Submodules** (`Submodules.swift`, spec §4.2 step 4). The snapshot's tree already pins each
submodule (a gitlink is a commit id, covered by the tree check); what it lacks is where to fetch
it, and only the controller knows that (its `.git/config`, the superproject's remote for a
relative URL, its `insteadOf` rules). So the snapshot carries `SnapshotRef.submodules`, one
`{path, commit, url}` per gitlink, nested ones included, with the URL already resolved and any
credentials stripped (an http(s) URL's userinfo, another scheme's password; the host fetches with
its own). Before
anything is recorded or sent, a populated submodule with uncommitted or untracked changes is
refused (`submodule_dirty`), as is one at a commit no remote-tracking branch or tag of it contains
(`submodule_unpushed`, a local-refs check: no network on every run), and a nested repository that
has no URL (`submodule_no_url`). On the host, after the superproject's tree is verified, each
gitlink is fetched into a per-URL bare cache, `<state root>/submodules/<controller slot>/`, kept
across runs, and placed as a `git worktree` of that cache at its path, recursing into nested
submodules. Placement runs after the store lock is released (a slow fetch must not stall the
repo's other syncs), under each cache's own lock. The fetch is a shallow one of the pinned commit;
only a server's refusal of exactly that ("unadvertised object", "not our ref") earns a full fetch,
and a connection or auth failure is final. It is bounded: http gives up below 1000 B/s for 60 s,
ssh runs in batch mode with a 15 s connect timeout and 15 s keepalives, and cancelling the run
SIGKILLs git's process group (`GitRunner.offload` ties every git it runs to the calling task).
Transports are `git`, `http`, `https` and `ssh`, plus `file` for the controller's own pins only. A
nested gitlink with no pin falls back to its parent's committed `.gitmodules`. A URL the host
cannot reach fails the checkout as `submodule_fetch_failed`, naming the path, the URL (credentials
redacted) and git's reason line. The controller's excludes apply inside submodules too (their
`clean` and the end-of-run status). `host ls --disk` lists each cache under the repo `submodules`,
and `host prune` deletes the caches no remaining checkout uses. The run's idle-sleep assertion is
held from acquire, so a long fetch does not let a Mac host sleep. A host advertises the
`submodules` capability; the controller refuses to sync a snapshot with submodules to one that
does not (`submodules_unsupported`), or whose capabilities it does not know yet, mid-reconnect
(`host_unavailable`), because it would drop the pins and run against empty directories. A
submodule-free snapshot is byte-identical on the wire to what earlier builds sent.

**Companion repos** (`Companions.swift`, `CompanionPlacement.swift`; `flightdeck run|up
--include-repo <path>[:<dest>]`, `include_repos` in `delegate.toml`; spec:
[the include-repo design](superpowers/specs/2026-11-09-include-repo-and-on-online-design.md)). A job
sometimes needs a second repository next to the one it runs in: quarry's `mix.exs` reads
`../../jsengine`, a sibling checkout whose local commits the host cannot fetch. Each companion is
synced **exactly as the main tree is**: `Snapshotter` on the companion's own top level (tracked
plus untracked-not-ignored, its own `.gitignore`, its own submodule pins and checks, LFS refused),
then the same `sync.tips`/`sync.push` pair into the host's store for **that repo's own root
commit**, keyed by that repo's own `wtKey`. A repeat run sends only what the host lacks, and two
worktrees naming one companion share a store. The pins travel inside the main ref
(`SnapshotRef.companions`, `{dest, ref}` each), so `run.start`, `service.sync` and `reapply` carry
them with no op of their own; the field is omitted when empty and read with `decodeIfPresent`, so
a companion-free snapshot is byte-identical on the wire. `dest` is relative to the host checkout,
default `../<repo name>` (the checkout's sibling, as the local layout has it); the paths in
`delegate.toml` are relative to the worktree, on the command line to the cwd, merged top level,
recipe, command line (one dest for two repos is `include_repo_conflict`). On the host, after the
main tree is applied and verified and its submodules placed, each companion becomes a **per-slot**
`git worktree` of its own store at `<slot dir>/<dest>`: `checkout --force --detach`, `clean -fd`
with the companion's own excludes and never `-x` (its build output survives), its submodules
placed, its tree verified (`tree_mismatch` names it), the same recover-by-rebuild under an
exclusive lease. A shared companion pool would need a second lease per run; per-slot has neither
that nor submodules' trouble. `dest` is checked on the controller (`invalid_include_repo`) and
again on the host (`CompanionDest`: relative, no empty or `.` component, one leading `..` at most,
inside the slot directory, not the worktree, `.git`, a reserved name or another companion).
Three places where a companion beside the tree can be mistaken for the tree, and are not: a
**sibling** companion sits in the slot directory beside the main worktree, so
`Workspace.worktreeNames` (`existingCheckout`, `usage`, retention) takes the one whose `.git`
points into the slot's own store and carries no `fd-companion` mark in its admin dir (the mark is
needed because a companion that is another clone of the same repo shares the store); an
**in-tree** dest is written as `/<dest>/` into the slot's `flightdeck-excludes` before the main
`clean`, so neither it, nor the result commit's `add -A`, nor the end-of-run status sees it; and
pool **sharing** also compares every companion's `(dest, commit)`. A reused slot loses companions
the next apply no longer names (recorded in the slot's `.fd-companions`), or a build would read a
stale sibling. Nothing inside a companion comes back (as with submodules): the run's output ends
with one `flightdeck: warning:` line per companion whose tracked files it changed. A host
advertises `include-repo`; the controller refuses a snapshot with companions to one that does not
(`include_repo_unsupported`) or whose capabilities it does not know yet (`host_unavailable`).
`exec` refuses `--include-repo`; `sync <service>` re-ships the companions the service was started
with, stored on its run record (`CompanionSource`). Companion stores are ordinary repo stores
under `workspaces/<controller>/<root>/`, listed by `host ls --disk`; a slot's companion bytes
count under the main worktree's row, and `host prune <repo>` deletes the slots, so their
companion worktrees, while the companion stores stay until pruned by their own repo.

**Results come back two ways.** Tracked changes are committed on the host as a child of the
snapshot (`refs/fd/results/<run>`) and fetched as a one-commit bundle. The host keeps it until the
controller sends `run.ack` after storing that bundle, or for 24 h. The spec had the host drop it
once fetched; a host that dropped it after its own last write would lose every result whose
connection died before the Mac's copy landed, so the controller's ack is what releases it. It is shown by `flightdeck diff` or merged by `flightdeck apply` three-way against the *current*
worktree, so edits made during the run conflict instead of being overwritten. `apply = "auto"`
applies on completion and falls back to review on a conflict. `ResultApplier` trusts nothing the
host sends: a path into `.git`, through a symlink, or colliding with another after case and NFC
folding is refused as `unsafe_path` with nothing written. Nothing inside a submodule (or a companion repo, above) comes back:
the host's result commit leaves every gitlink at its pin (its `add -A` excludes them), the run's
output ends with a `flightdeck: warning:` line naming each submodule the run changed, and
`ResultApplier` drops any gitlink change (and anything beneath one) a result carries, so a host
that predates this cannot delete or scatter a submodule either. Artifacts (`--fetch`, recipe `fetch`)
are tarred on the host at exit and unpacked over local files only where those are ignored.

**Execution** (`Runner`, `OutputSpool`). A run is `$SHELL -lc '<cmd>'` in its own process group,
in the checkout plus the CLI's relative subdirectory, with the host's login environment plus
`--env` and recipe `env`; the controller's environment is never sent. Output is spooled to
`runs/<id>/` (64 MiB cap, oldest dropped first) and carried in `event` frames of at most 64 KiB, each
with its byte offset, so a CLI or an app that reconnects resumes exactly where it left off. A run
outlives its controller's connection, but not the hostd: on SIGTERM the hostd downs every service
(running its `down` command) and cancels every run inside launchd's 20 s exit timeout, and each
run's process group is recorded under `runs/<id>/` so a hostd that crashed kills the survivors when
it next starts (launchd kills only the hostd's own group, and every run leads its own). Run ids are
`<boot epoch, base 36>-r<n>`, unique across hostd lifetimes, so a restarted hostd can never hand an
old id (and its result ref) to a new run. Cancel is SIGINT, then SIGTERM after 10 s, then SIGKILL
after 10 s more. `--pty` is output-only in v1. Every run holds an idle-sleep assertion (IOKit on
macOS; on Linux `systemd-inhibit`, which has never run under a real systemd: **unverified live**,
like child reaping there, FOLLOWUPS).

**Exit codes are the contract an agent reads.** The remote command's own code; `128+n` for a
signal; **125** with one `flightdeck:` stderr line naming the host and the next step when delegation
itself failed (a `DelegationError`, `Preflight.swift`); 124 for a `wait` that timed out while the run
carries on. A `long` recipe or `--detach` prints the run id and exits 0 at once, so an agent's tool
timeout never kills a long build; `wait` (default 9 minutes) then picks it up.

**Preflight before anything remote** (`Preflight.swift`, spec §7). In order: config and host,
connection and capabilities, local `include`/`fetch` checks, binding every local port, the host's
remote port check, the screen check. A failure releases whatever was reserved and exits 125 with
nothing changed on either machine.

**Services and ports** (`PortForwarder`, `PortReservation`). `up` starts a run that pins its
checkout and lives until `down`. Each forwarded port is a `127.0.0.1:L` listener on the Mac; every
accepted connection becomes a channel, and the host dials `127.0.0.1:R` for it (`port.open`). A
service goes down when its tab closes (`FleetService` calls `DelegationService.sessionClosed` on the
store's `sessionRemoved` event), on `down`, or when no controller has been connected for its orphan
timeout (30 minutes by default). Port forwards are not rebuilt after an app relaunch (FOLLOWUPS).

**Screen runs** (`ScreenLease`, `ConsoleSession`, HostKitDarwin). `screen = true` waits for the
host's single screen lease and prints who holds it. On macOS the preflight refuses a host with no
console user or a locked screen; while the lease is held the hostd keeps the display awake and
shows a small "don't touch" panel. Linux refuses screen runs in v1. **Unverified live:** whether an
XCTest UI suite actually runs from the hostd LaunchAgent (probe P3) and whether
`CGSessionCopyCurrentDictionary` reports the lock reliably from it (P4); both are on the maintainer's
checklist in [DELEGATION-PROBES.md](DELEGATION-PROBES.md).

**Ownership and scope.** A run belongs to the tab whose control token started it: another tab gets
`not_found` for it, a human shell sees everything (`DelegatedRun.isVisible`). `ps`, `logs`, `diff`,
`wait`, `recipe ls|check` and `host ls --disk` are read-only scopes; every other delegate request is
an own-session write, and `host prune` (every tab's checkouts) is fleet-wide. Paired phones are
refused (`out_of_scope`). On the host, a run belongs to the controller slot that started it, and any
other slot gets `unknown_run`. Revoking a controller stops its work at once: its runs are cancelled,
its services downed, and a `run.start` still in flight is refused. **That scoping is hygiene, not
isolation:** every controller's commands run as the host user, so a paired controller's run can read
`controllers.json` (every controller's key), drive the admin socket, and reach other controllers'
`workspaces/` and processes. Pair only machines you would give a shell. The app's runs persist in
`delegation.json` beside `sessions.json` (`RunRegistry`), with its own ids (`r7`) never reused;
finished runs older than 14 days, or beyond the newest 500 per host, are pruned together with their
output copy and result bundle, and saves are coalesced and written off the main actor.

**`delegate.toml` and transparent routing** (`DelegateConfigParser`, `RecipeWriter`,
`RouteMatcher`, `RouteShims`). `.flightdeck/delegate.toml` holds `default_host`, `include`,
`[recipe.<name>]` tables and `[[route]]` rules; the parser is a bounded TOML subset (nesting depth 32,
so a hostile file is an error, not a crash). `recipe add` rewrites only that recipe's table. Every
tab gets a shim directory, `<state dir>/route-shims/<session id>/`, first on its `PATH`: one symlink per
routed command name, all pointing at the bundled `Resources/RouteShim/flightdeck-route-shim.sh`. The
shim calls `flightdeck route-exec <name> -- <args>`, which delegates on a match and otherwise execs
the real binary from `PATH` minus the shim directory. `DelegationBootstrap` builds the directory from
`SessionStore.launchEnvironment` (fresh launches and reattaches alike), sets `FLIGHTDECK_CLI` (this
build's CLI, so an older `flightdeck` on `PATH` is never the one asked) and `FLIGHTDECK_SHIM_DIR`,
rebuilds every tab of a project when its `.flightdeck/` changes (one `RouteShimWatcher` per project),
and removes the directory when the tab closes. `FLIGHTDECK_NO_ROUTE` set to anything but empty or
`0` bypasses routing (the shim and the CLI agree). The bootstrap is built before the store, because
the store launches its restored tabs inside its own initializer, and never under a UITest reset.
A login shell's own startup files put the system directories back in front (measured: under fish the
shim directory ended 40th of 43 entries, under zsh 18th), so the shell re-prepends
`$FLIGHTDECK_SHIM_DIR` after they ran, from snippets in `Resources/RouteShim/`: fish through a
`vendor_conf.d` file reached by `XDG_DATA_DIRS`, zsh through a `ZDOTDIR` wrapper that sources the
user's own files first, bash through `PROMPT_COMMAND`, each also on every prompt. Tested with real
login shells; **unverified live** in a real tab. A guided tab's directory also holds an `fd-guide` link,
which `DelegationBootstrap` keeps across rebuilds (see "Guided mode").

**Agents learn it from a skill** (spec §9). Claude gets `Resources/ClaudePlugin/skills/delegate/`
through the plugin it is already launched with (`/flight-deck:delegate`); codex gets the same file
copied to `$CODEX_HOME/skills/flightdeck-delegate/` (`CodexDelegateSkill`, which leaves a copy the
user edited or deleted alone; a Debug build skips the copy, so it never writes the real `~/.codex`). Probe P1 showed a skill added under `--plugin-dir` does not appear in
a running claude until `/reload-plugins`, and under fd-abduco a tab's claude outlives an app update.
So at launch the app fingerprints the bundled plugin (`PluginReload`); when it changed, every claude
tab whose daemon was already live becomes stale. The stale set is kept in `UserDefaults` across runs.
A stale tab is sent `/reload-plugins` through the gated `inject` only when the user activates it
(selected, app frontmost), only while the status registry says idle, and after any queued rename or
prompt. The store then reads the box back. If the command is still there, the Return was lost: the
store clears every copy, puts back any draft behind them, and tries again at the tab's next
activation. The command flips the registry row
busy for about 90 ms; for a few seconds after sending it the store ignores that tab's idle/busy
edges, so the reload neither marks the tab unread nor resets its "active N min ago".

**At launch and on reconnect** `DelegationBootstrap.connect` hands `FleetService` the service
`DelegationServiceFactory.live(hostService:sessionTitle:)` builds, before either socket starts.
The service's `init` calls `resumeWatching()`, and the factory points `LiveHostDirectory.onHostOnline`
at it, so a run or service from before a relaunch is watched again as soon as its host is up,
without anyone having to `wait` on it first. Each run's output is mirrored to disk under
`<state dir>/delegation/`, keyed by this Mac's run id (`RunMirror`), so a reattach asks the host
only for the bytes the copy lacks, and `logs` of a finished run answers with the host offline. A
reattach that gets `unknown_run` (the hostd restarted, so the run is gone) ends the run as died,
exit 125, instead of leaving it running forever; `down` treats it as already down.

**A run that never ran** (a tree mismatch, a locked screen) is reported by the host as one
synthesized `flightdeck: <reason>` output line and `exited(125)`: the wire has no failure event.

**Tested end to end** by `DelegationLoopbackTests` (the factory-built service over a real TLS link to
an in-process `DarwinHostServer`, real processes in temp repos, including `logs` replay across a
relaunch and a real service downed by a shortened orphan timeout) and, against the Linux hostd in a
container, by `test-hostd-linux-interop.sh run`. Neither has crossed to a real second machine.

## Agent skills and the session-start orientation

Every agent tab, whichever agent runs in it, gets the same bundled skills and the same short
orientation. Both texts live once, in the Claude plugin folder:

- `Resources/ClaudePlugin/skills/<name>/SKILL.md`: `delegate`, `peer-messaging`, `visual-provider`,
  `orchestrate` (open, drive, unblock and close other tabs), `session-history` (search past and
  parallel sessions), `code-index` (the machine-wide index through `flightdeck index`) and
  `bug-report` (draft a report about Flight Deck itself; see "Bug reports").
- `Resources/ClaudePlugin/context/session-start.md`: a few lines saying the tab is Flight Deck's,
  which skills exist, and to wait with `flightdeck wait`.

`CodexBundledSkillTests` fails when a skill folder is added and not given to the other agents.
`AgentOrientation` names the folders, preferring the materialized plugin copy, whose path survives
app updates. How each agent receives them, each probed against the installed CLI:

| Agent | Skills | Orientation |
|---|---|---|
| claude | the plugin (`--plugin-dir`) | `hooks.json` SessionStart runs `scripts/session-start.sh`, which prints the file |
| codex | `CodexBundledSkill.launchSet` copied into the account's codex home | one developer message through `thread/inject_items` after `thread/start` (`CodexAdapter.orient`); `developerInstructions` would replace the user's own, and a `-c` hook is only run once it is trusted (see `/switch-account` below) |
| OpenCode | `skills.paths` in `OPENCODE_CONFIG_CONTENT` on the server | `instructions` in the same value; both merge over the user's config (`OpenCodeServer.spawn`) |
| Gemini (agy) | `AgentOrientation.homeSkills` (the launch set plus `peer-messaging`) copied into `~/.gemini/config/skills/` | a managed plugin, `~/.gemini/config/plugins/flightdeck-orientation/`, whose SessionStart hook prints agy's `injectSteps` JSON, only when `FLIGHT_DECK_SESSION_ID` is set (`AgyOrientation`); agy has no per-session way to load either |
| grok | `AgentOrientation.homeSkills` copied into `$GROK_HOME/skills/` | `--rules '<the file, on one line>'` on launch and resume (`GrokAdapter.rulesFlag`); grok appends it to the system prompt for that process. A grok SessionStart hook runs, but its output never reaches the model |

`/switch-account` is a hook, not a skill, in every agent; its `switch-account` skill (in the launch
set, so in codex and grok, not in agy: `AgentOrientation.agySkills`) is only the model's fallback.
It ships in the plugin's `agent-skills/`, not `skills/`, so claude never loads it: claude refuses a
function-hook command that shares a name with one of the same plugin's skills, and that refusal
once threw out the whole `session.start` hook (`flight-deck.tsx` now registers each command on its
own and logs a refusal). Claude draws a pane from a function hook. Codex's and grok's TUIs draw nothing a third party can
fill, so each runs a blocking `UserPromptSubmit` hook, `scripts/prompt-hook.sh`, which hands the
payload to `flightdeck account prompt-hook --agent codex|grok` (below). grok gets
`$GROK_HOME/commands/switch-account.md` (its `/` menu lists flat `commands/*.md`) and
`$GROK_HOME/hooks/flightdeck.json` (`GrokHomeFiles`; a user-visible file, shown in `/hooks`, that the
product owner accepted for this feature, written by `installForLaunch` and never by a Debug build).
Codex's `/` menu lists no skills and refuses an unknown slash command, so its entry is the `$`
menu's `[Skill] switch-account`, i.e. `$switch-account` (the hook also takes `$flightdeck-switch-account`, the folder's name), submitted as literal text the hook sees; the hook
itself is in the `config` of `thread/start` and `thread/resume` on the shared daemon
(`CodexSwitchAccountHook`), never in the user's `hooks.json`.

grok and gemini tabs mint their own conversation id, so `createSession` never calls their
`prepare`; it runs `AgentOrientation.installForLaunch` before their tab launches instead. An
in-app smoke test found both homes empty while the install lived in `prepare`.

Files written into an agent's home follow the managed-folder contract of `CodexBundledSkill`: a
`flightdeck-` prefix, a digest sidecar, a folder the user edited or deleted left alone, and nothing
written by a Debug build.

The guide pack (`Resources/GuidePlugin/`) is not one of these skills. It is a second pack, kept out of
`ClaudePlugin/skills/` so a developer's tab never loads it and `CodexBundledSkillTests`' launch set stays
what it was, and every piece of it is gated on `FD_GUIDED`. See "Guided mode" below.

## Guided mode (`Packages/GuideKit/`, `Sources/FDGuide/`, `Resources/GuidePlugin/`, `Sources/FlightDeck/Guide/`)

Guided mode is for a person who is not an engineer. In a guided project every agent, whichever one runs
in the tab, gets a pack of skills and an orientation, runs without permission dialogs where it can, and
once the project's direction brief is confirmed cannot end a turn on a question, an offer or a step
handed back. Design: [the spec](superpowers/specs/2026-12-14-guided-builders-design.md); what is built is
Plan 1, [the plan](superpowers/plans/2026-12-14-guided-mode-foundation.md). The vault, Needs, the stacks and
the rails come in later plans, so nothing here raises a Need yet.

**The switch.** `GuideMode` (`developer`, `guided`, `guidedExplain`) is `Preferences.guide`, answered by
the first-run sheet ("Do you write code?": Yes, A little, No) and changed in Settings → Agents.
`ProjectSettings.guided` overrides it per project (Settings → Projects), where an explicit Off keeps the
record. `PreferencesStore.isGuided(project:)` and `explainsMore(project:)` are the only readers.

*The welcome screen.* `FirstRunSheet` draws the question over `WelcomeScene`, an airfield drawn in one
`Canvas`: the sky follows the answer pointed at, and the plane takes off before the sheet reports the
answer (about a second; at once under Reduce Motion). The picture is hidden from VoiceOver, and each
key carries its meaning in words. No answer is preselected, so Return does nothing until an arrow key
has picked one.

*The stage.* Beside the terminal of a guided tab, for a person who does not write code: the plan as the
conversation writes it, keys with the next things to say, and later the product, running. Contract:
[the spec](superpowers/specs/2026-12-15-new-project-stage.md). `GuideStage` is the model, one for each such
tab, in `SessionStore.guideStages`. What is drawn:

| File | What |
|---|---|
| `StageFace` | every decision with no view in it: what the stage says and offers for a state (`StageFace`), plan or product (`StageSurface`), beside or folded (`StageArrangement`), how the keys stand (`StageKeyGrid`), where the keyboard goes (`StageCursor`) |
| `StageHost` | the place in `RootView`. `StageSplit`, a `Layout`, gives the terminal its 80 columns and folds the stage into a strip under it where the panel would not fit; `StageMenuController` is View > Hide Plan and Use Plan with Keyboard (⌥⌘Return), in the menu only while some tab has a stage |
| `StagePanel`, `StageConsole`, `StageRoute`, `StageScene` | the panel, its keys, the plan drawn as a flight route (a stop per part; nothing in it can be clicked or looks blank), the airfield (`Airfield`, shared with the welcome screen, as `ConsoleKeyCap` is) |
| `StageBelt`, `StageCargo` | the baggage belt above the keys, and what is on it. Files dropped anywhere on the panel are copied into the product's `your-files` folder (500 MB each, never over one that is there), which is also the list of what the belt shows. Once it is the person's turn and the prompt is empty, the agent is told their names in a typed sentence |
| `StageProduct` | a `WKWebView` with a data store that keeps nothing and no script bridge. `StageWebRules` lets its pages load `http` on this Mac and nothing else; another site opens in the browser after a click, or after the person says so when a script tried |

The terminal's size follows the window and whether there is a stage, never what the stage shows: the folded
strip has one height and an opened plan lies over the terminal. Each size the terminal is given reflows its
grid. The panel never takes the keyboard by itself, and gives it back after a key is pressed. Its words
follow the terminal's text size (View > Bigger), because macOS tells an app no text size of its own.

*The renderer.* In every claude tab of a person who answered No or A little, `GuideLaunch.claudeRenderer`
sets `CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1`: claude's classic renderer, and no startup question about the
fullscreen one. It follows the person's answer (`guideMode`), not the project, so a coder with one guided
project keeps claude's own choice. It also means `/tui fullscreen` has no effect for that person.

*The first run.* The sheet is offered when the app starts with no `sessions.json` and nothing answered
(`FirstRun.shouldPresent`), so an upgrading user is never asked. A mode chosen in Settings is an answer.
Once on screen the question is noted as pending, and a launch after a crash asks it again, since by then
the first tab is in `sessions.json`. It is never offered under XCTest or with `-FlightDeckStateDir`, where a
modal sheet would cover the terminal a test drives; `-FlightDeckOfferFirstRun YES` asks it there all the
same, whatever was answered. The answer is then saved in the preferences every build on the Mac shares,
unless `-FlightDeckPreferencesSuite` names others.
The first tab is already open behind the sheet, in the home folder and launched as a developer's. "No" and
"A little" make `~/Products/First product` (or `First product 2`, the next free name; a plain folder, no
git), open a guided tab there as its own project and select it. The first tab, and the home folder's row with
it, goes without a trace in Recently Closed if nothing was done in it, and stays if something was
(`SessionStore.guideFirstTab`). When the folder cannot be made, the guided tab opens in the home folder.
The window then grows until the plan fits beside the terminal, as far as the screen allows
(`StageArrangement.roomy`): at its first size, 1000 by 700, the stage would only ever be seen folded.

*The whole of it, live.* `scripts/test-ui-guided-live.sh` takes the first run from "No" to a product in the real
app with the real claude, on the UI-test Mac (`GuidedLiveUITests`). With `FD_GUIDED_LIVE_SCRIPTED=1` a local
server answers for the model (`scripts/guidedprobe/scripted_model.py`): no cost, no sign-in, and no word on how a
model follows the skill. Without it, it spends real turns and needs that Mac's claude to be signed in.

*One folder, one product.* The home folder is never a project (`GuideProject.locate`): a brief there would
govern, and be overwritten by, every product. `fd-guide brief status` answers `"project": null` in a tab
there, both gates stay open, and `guide-start` asks what the product is called, makes `~/Products/<name>`
and moves the conversation into it with `flightdeck move self`, which opens the folder as a project and
restarts claude with that project's variables. `move` takes claude conversations only, and `flightdeck new`
only a project that is already open, so for another agent, and for a second product asked for in the first
one's project, the skill names File > Add Project… instead.

*Switching later.* A tab's environment is fixed when its shell starts, so a project switched on reaches a
running tab only when its shell starts again. Switched off, it reaches the tab's hooks at once: the app
writes a marker file for the project in `<state directory>/guide-off/` (`GuideOffMarker`, named by a digest
of the path), every guided tab was told where its own would be (`FD_GUIDE_OFF`), and `fd-guide` and the
orientation hooks take a marker for "not guided". Switching on removes it. No marker means "as launched".
`GuideGate` reads the current preference, so it follows the switch both ways.

**GuideKit** is the rules, in a Swift 6 package of Foundation and CryptoKit only, so a hook starts fast
and the package tests without the app (`scripts/test-guidekit.sh`, run first by `test-logic.sh`):

| Type | What it decides |
|---|---|
| `GuideProject`, `GuideContext` | the nearest `.guide/` from a folder up to the tab's project and no higher; whether a tab is guided, explains more, or is a worker, from its environment (only the exact values count) |
| `GuideOffMarker` | whether guided mode was switched off since the tab was launched |
| `Brief` | the brief's state from two files, below |
| `Plan` | the brief read for the stage: its name, the five sections, and whatever else it holds. It loses no line, since the person approves the file |
| `StageRules` | what an agent may put on the stage, refused with one sentence; the standard keys |
| `VisibleText` | which characters draw nothing, spelled out on the card and the stage and refused in a key |
| `DecisionLog` | the append-only log; an append locks the `.guide/` folder, so two tabs at once lose no entry |
| `TurnJudge` | whether a final message ends on a click instruction, a hand-back, an offer or a question, in that order, with the reason to give the agent. A click instruction is a sentence that starts with it, outside code and quotes; it and an offer count only in the last 400 characters or so. What it says of a bug report that waits in Flight Deck is left out of the first three ("Bug reports"): sending one is the person's alone, and a redirect would tell the agent to do it |
| `ShellWords`, `CommandPolicy` | the deny rules: a command split into simple commands and judged by each one's own words |
| `AutoApproval`, `ProjectBounds` | what may be approved with nobody asked: files inside the project and public pages, never a command; see "The approval policy" |
| `HookCodecs`, `AskGate`, `StopGate`, `HookRunner` | a hook's payload in, the agent's own answer format out. It checks the environment first (a developer's tab costs no disk read), then the off marker, then the brief |
| `HooksManifest` | the agent-neutral hook list (`hooks.manifest.json`) rendered as claude's `hooks.json`; a test pins the two together |
| `FDGuideArguments` | the `fd-guide` command line |

**`fd-guide`** (`Sources/FDGuide/main.swift`, embedded at `Contents/MacOS/fd-guide`) is a thin shell over
GuideKit. Each command prints one JSON object, with five exceptions: `plan` and the stage's three print nothing but a refusal, `brief show` prints the file, `brief
request-confirm` prints the sentence `flightdeck guide confirm-brief` answers with, and a hook prints its
decision in the agent's own format, or nothing. Exit codes: 2 usage, 3 no project or no brief, 1 anything else; `request-confirm` has its own, below. A hook never fails closed on its own error, so a malformed
`hook …` line exits 0 and silent (exit 2 blocks in claude); the gate in Flight Deck still covers it.

| Command | For |
|---|---|
| `brief status` | `{guided, role, explain, brief: absent\|draft\|confirmed\|stale, project}`; `guided` is `FD_GUIDED == 1` and no off marker; `project` is the tab's folder even before a brief exists, and null in the home folder |
| `brief show` · `brief confirm --via plan-approval` | the brief; recording the person's approval |
| `brief request-confirm` | raises the confirm card (below) |
| `plan NAME [--ready]` | a turn's one command (`PlanInput`): the plan, `---` and the keys on stdin, checked whole, then written and sent. 0 also without a stage, 2 refused and nothing changed, 74 could not be written; with `--ready` it goes on as `brief request-confirm` |
| `keys [JSON\|--clear]` (or keys on stdin) · `show URL` · `building TEXT\|--clear` | the stage (below): 0 done, 2 refused with one sentence, 69 no stage open |
| `decide --what W --why Y --undo U [--instead I]` | one entry in `decisions.md` |
| `gate judge [--raised-need]` | `TurnJudge` over stdin |
| `hook ask-gate\|stop-gate --agent A` | a native hook's whole body |

**The project's files** are in `.guide/`, found by walking up from the agent's folder to the tab's project
folder (`FD_GUIDE_ROOT`) and never above it: without that end, a brief in the home folder governed every
project below. The home folder's own is never read. A git worktree outside the project uses its own `.guide/`, or the project's if it has none;
any other folder outside is ignored, and the project's answers. `GuideGate` looks the same way, from the
tab's transcript directory. The files are `direction.md` (the brief, committed), `direction.confirmed.json` and `decisions.md`. A confirmation
holds the SHA-256 of the brief's exact bytes, whole-second time, `via`, and the approved text itself (used only if
it still has that digest), so the brief is `confirmed`
only while its bytes are the ones confirmed: any edit makes it `stale` until reconfirmed (an amendment),
and a brief never confirmed, or with an unreadable confirmation file, is `draft`. Both leave the gates
open: a gate acts only on `confirmed`. A decision is `## <ISO time> — <what>` then `Why`, `Instead of`
and `To change` lines; newlines in a field fold to spaces, so no field can forge a heading, and a log
that cannot be read makes the append throw rather than be overwritten.

**The brief confirm card.** `new-project` and `guide-start` ask every agent for the approval the same way,
with `fd-guide brief request-confirm`, in the background so that the person can still talk. Only when that exits
69, which says no app was there to ask, does claude go to its own plan mode. The skill then runs
`fd-guide brief confirm --via plan-approval`, the only `--via` the command line takes: `card` is the app's to
write, or an agent could confirm its own brief and say the person had. `request-confirm` runs `flightdeck guide confirm-brief --project P --wait`. It finds
that CLI through `FLIGHTDECK_CLI`, then beside its own executable, then on `PATH` (`FlightDeckCLI.locate`),
because the commands of a shared codex or OpenCode server have no such variable.

On the control socket this is the request `guide.confirmBrief {project, wait}` (`FleetRequest`), so an older
app answers `unsupported` and keeps the connection. The replies are `briefWaiting`, once a card is up, and
`briefConfirmed {confirmed}`; without `wait` it is `ack`. It is local only, `.readOnly` refuses it,
`.ownSession` allows the caller's own project, and an intake runner may never ask. `SessionStore.briefProject`
accepts a project that is open and guided, or a worktree one of its tabs works in, and looks for the brief
no higher than that project. `BriefConfirmQueue` shows one card at a time, and a second request for a brief
joins its card.

The card (`BriefConfirmCard`) shows the brief's source, with nothing hidden and unprintable characters spelled
out. It comes up over a terminal somebody may be typing in, so it takes no key until the person puts the
keyboard in it: with a click in the text, with VoiceOver, or with ⌥⌘Return. From there Space, the arrows and
Page Down read, Tab goes to the buttons and Space presses. Nothing answers for a second after any text
appears, and **Confirm needs the end of the brief to have been on screen**; "More below" pages down to it, and a
brief that fits counts as read. Every way to answer ends in `BriefCardState.answer`, which checks both again.

Confirm writes the confirmation with `via: card`, and only for the exact bytes on the card; if the file
changed, the new text is shown instead, to be read again. Keep editing writes nothing. The card does not
depend on the command: a CLI that stops waiting leaves it up. The answer is typed to the tab that asked
(`BriefAnswer`) when no command of its own waits, and also when the tab is idle, because codex hands a slow
command back to its agent and keeps it running with nobody reading it. `GuideGate` counts that message neither
as the person nor as its own redirect.

While a card is up the queue looks at the waiting briefs once a second. One confirmed elsewhere closes its card
as confirmed; one that was deleted, or can no longer be shown, withdraws it, and the command or the tab hears
why. A card also comes down when every tab that may have asked is closed, when the project is no longer guided,
or when the app quits.

*One sheet at a time.* Every sheet of the main window takes its turn through `RootSheets`
(`.sheet(.brief, in: sheets, …)` in `RootView`): the one that is up stays until it is answered, and the others
follow in the order they were asked for. Left to itself SwiftUI shows the one whose modifier is innermost and
pushes out the one that is up, so a bug report took the place of a brief being read.

The card is a sheet over Flight Deck's window, so a person in another app is told with a notification for the
tab that asked ("Your direction is ready to confirm."), as for a ready plan: once for each card, none while
the app is active, taken back with the answer or the card. A tab has one notification, so a dialog of the
agent's own takes it over, and the card's returns when that is answered; a card that comes or goes meanwhile
leaves the dialog's alone. The tab's row, and its project's when collapsed, show it as waiting for the person
(`SessionStore.sidebarStatus`). `BriefConfirmQueue.onChange` reports every change, a card that closes by itself
included. Only what is drawn changes: `statuses` keeps the agent's own report, because
prompts, moves and `GuideGate` go by it. Both are in `BriefCardNotice.swift`. A request that names no tab
(OpenCode) is shown on the first tab that may have asked. The phone is told nothing (FOLLOWUPS).

| Exit | `request-confirm` and `confirm-brief --wait` |
|---|---|
| 0 | confirmed |
| 1 | the person chose Keep editing, and nothing else |
| 2 | refused: not open or not guided, outside the tab's scope, a brief over 32 KB or not text, or a usage error |
| 3 | no brief |
| 69 | nobody answered: the app is absent or quit, `flightdeck` is missing or was killed |

**The stage** (`GuideStage`, `GuideStages`, `StoreGuideStages.swift`; [the contract](superpowers/specs/2026-12-15-new-project-stage.md))
is the model of the panel beside the terminal: the plan as it is written, up to four keys with the next things
to say, the approval, and the product. A tab has one only when the person said they do not write code, the project
is guided and the tab is no worker's (`GuideLaunch.hasStage`); `GuideStages.isShown` is the person's own choice to
hide it, remembered. For a coder the dictionary is empty, and every hook below is a look at an empty dictionary.

It is told two things, that something was sent (`submitPrompt`) and what the agent changed. The rest it looks at on
`maintenanceTick` and at each status commit: the tab's status, the prompt, and two `stat`s for the brief and its
confirmation, which catch a file created, replaced, written in place or deleted alike. It starts no timer of its own.

- *Keys belong to one reply.* Those the skill sent in a turn appear when it ends, and go when anything is sent. With
  none sent, the last reply is read and a standard set follows: one after a question, another otherwise.
- *A key types its sentence* through `submitPrompt`, like a message from the phone, so `GuideGate` counts it as the
  person speaking. `press` reads the screen again first, and with text in the prompt it only dims the keys. New keys
  take no press for half a second, whatever the view draws. A message whose turn is never seen gives the keys back.
- *A dialog's choices become the keys* when all of them can be shown (one question, one answer, four options at most,
  or a permission's allow and deny). Otherwise there are none and the view says to look at the terminal. A dialog
  `GuideGate` has in hand is not the person's and is not shown.
- *Approval is the brief card in another place.* `BriefCardState` holds the same rules (up for a second, read to its
  end), and `BriefConfirmQueue` the same requests: a brief on the stage of a tab that asked gets no card
  (`isOnStage`), and gets one when the panel is closed. The button is there as soon as all five sections are
  filled, or when the agent asks. "Keep the old plan" writes the approved text back; a waiting `request-confirm`
  then exits 1, and the tab is told why (`BriefAnswer.keptOld`), because the exit code cannot.

`fd-guide keys|show|building` runs `flightdeck guide stage CHANGE`, which sends `guide.stage {change}`. The request
names no tab: the app takes the caller's from its token (or codex thread), so a tab can change only its own stage, and
a phone is refused. `change` is text because FleetKit is compiled for the phone and GuideKit is not; `StageRules`
checks it in the tool and again in the app. An OpenCode server's commands carry no tab, so its stage gets the
standard keys.

*The opening.* A new conversation in a project with no brief starts by itself, so the person never faces an empty
prompt (`SessionStore.opensNewProject`): claude is launched with `-- '/fd:new-project'` behind every flag
(`ClaudeSession.opening`; `--add-dir` would otherwise take it for a folder), and waits with it behind its own setup
screens. Any other agent has the request in words at the head of its prompt queue. Only `newSession` and
`createSession` do this, so a resumed, restored, reopened or forked conversation is never asked twice. A claude tab
with a stage also gets `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false`: a guess written into the empty prompt looks on the
screen like words the person typed, and dimmed every key.

**The tab's environment** (`GuideLaunch.environment`; empty outside a guided project, so a developer
tab is byte-identical to before):

| Variable | Value |
|---|---|
| `FD_GUIDED` | `1`. The pack's hooks, agy's start script and `fd-guide` do nothing guided without it |
| `FD_GUIDE_ROLE` | `worker` or `guide`: which orientation, and whether the hooks gate |
| `FD_GUIDE_ROOT` | the project's folder, where the search for `.guide/` ends |
| `FD_GUIDE_OFF` | the project's off marker, whether or not it exists |
| `FD_GUIDE_EXPLAIN` | `more` for "A little", else `normal`; `brief status` passes it on to the skills |
| `FLIGHTDECK_GUIDE_BIN` | the bundled `fd-guide`, when it can run |

One value is sent outside a guided project: `FD_GUIDED=0` (`GuideLaunch.standDown`), in the thread config of
an ordinary codex thread on an account whose home already holds the guide skills. A bare `codex` typed in a
guided tab starts the account's shared daemon with that tab's environment, and every thread's commands
would then read `FD_GUIDED=1`. A developer whose account never ran a guided tab is sent nothing.

The tab's shim directory also links `fd-guide` (`GuideLaunch.tools`), and since a rebuild removes every
link it is not told about, `DelegationBootstrap` keeps each tab's extra tools and passes them again on
every `.flightdeck/` change. A relaunched app drops the `FD_GUIDE` prefix from what it inherits
(`LaunchEnvironment`; `FD_GUIDED` alone is enough to mark the launch as an agent's), or a developer's tab
opened from a guided one would be guided. **The worker
marker** is `Session.isSwarmWorker`: the tab was opened by the swarm's spawner (`swarmAgent`, saved in
`sessions.json`), or carries an intake stamp. A worker keeps the command policy and the rails but loses
both gates, because nobody is there to answer it and its `BLOCKED:` line is how the swarm hears it is
stuck. The mark is set at birth: a worker a person takes over stays one, and a worker's conversation
resumed from search opens as a person's tab.

**The guide pack** (`Resources/GuidePlugin/`) is shaped like a claude plugin named `fd`:
`skills/new-project` (the conversation from "What would you like to make?" to an approved brief, which it writes
as a draft after each answer, with keys for the stage, in one `fd-guide plan` a turn), `skills/guide-start` (amendments, and a folder for each
later product) and `skills/guide-explain` (read-only explanations from the decision log), `context/guided-start.md` (the orientation) and
`guided-worker.md` (a swarm worker's: decide, log, `BLOCKED:`, interview nobody),
`hooks/hooks.json`, `hooks.manifest.json` and `bin/fd-guide-hook`. Every skill's first step is
`fd-guide brief status`, and it stops unless that says the project is guided, because grok, agy and codex
keep the skills in the account's home, where other projects see them. `fd-guide-hook` exits first unless
`FD_GUIDED` is `1`, and prints nothing and exits 0 when it cannot find `fd-guide`. `GuidePluginLocation`
runs claude from a copy under Application Support (`materializedDirectory`), because claude writes
declarations into any plugin directory and a write into the signed bundle would break its signature; a
failed copy falls back to the bundle, since a guided tab with no gate hooks is worse than a broken
signature. An app update refreshes the copy at startup (`refreshAtStartup`), and a guided claude tab still
running from before reloads its plugins when it is next activated (`PluginReload`).

How each agent receives the pack. After the orientation, every agent but claude, and no worker, is also told
where each skill's file is, for a home whose copy the person deleted (`GuideLaunch.skillFiles`; for grok
`skillFolder`, which names the folder once because the tty cuts its launch line at 1023 bytes). Tabs of grok and agy are their own processes and see the tab's
variables. Codex and OpenCode run a session's commands in a shared server, so they are sent theirs:

| Agent | Skills | Orientation | Variables |
|---|---|---|---|
| claude | the pack as a second `--plugin-dir` (`GuideLaunch.claudeOptions`, idempotent) | the pack's SessionStart hook prints the file | the tab's |
| codex | `CodexBundledSkill.guideSet` copied into the account's codex home when a guided tab starts, then one `skills/list` with `forceReload` | a second item in the same `thread/inject_items` after the normal orientation (`CodexAdapter.guideOrientation`) | `shell_environment_policy.set` in the `config` of `thread/start` and `thread/resume` |
| grok | copied into `$GROK_HOME` (`SessionStore.copyGuideSkills`) | a second file in `--rules "$(cat …)"` (`GrokAdapter.guideFile`) | the tab's |
| agy | copied into `~/.gemini/config` | a second rendering in the orientation plugin, which `session-start.sh` prints only under `FD_GUIDED=1` | the tab's |
| OpenCode | `skills.paths` on a server spawned with a guided tab on the account (`OpenCodeServing.guidePack`) | one message per new session with `noReply`, which starts no turn (`OpenCodeAdapter.prepare`) | the command itself: `FD_GUIDED=1 FD_GUIDE_EXPLAIN=… FD_GUIDE_OFF=… FD_GUIDE_ROLE=… FD_GUIDE_ROOT=… '<path>/fd-guide' brief status`, written out in the message |

Codex: the skills are copied once per account per run, not with `launchSet`, so an account that never
runs a guided tab never lists them; a restore installs once per account and names every guided folder in
one `skills/list`. The variables were probed on codex-cli 0.177.4 with `thread/shellCommand`: the table
merges with the user's own `set`, ours winning on a name, but a user's `include_only` that does not list
them drops them. `PATH` is not sent, so the orientation and each skill say to run
`"$FLIGHTDECK_GUIDE_BIN"` when `fd-guide` is not found. A thread older than its project's guided switch
gets no orientation, the rule the normal orientation has. Whether an account's home holds the skills, for
`FD_GUIDED=0` above, is looked up off the main actor at a tab's create, move or restore, and only a yes is
remembered (`SessionStore.settleGuideSkills`). Grok and agy: a new tab waits for the copy; a
restored one launches at once, so its copy races the agent's start. OpenCode: the message also names each
guide skill's file, for a server that does not list them, and repeats the session's model and agent,
which OpenCode would otherwise resolve again and write back to the session. A resumed session already
holds it. See FOLLOWUPS, "Guided OpenCode tabs", for what that leaves out. All the files written into an
agent's home follow the managed-folder contract above.

**Permission profiles.** A guided person cannot judge a permission dialog, so each agent runs its own
mode for working without them where it has one:

- *claude:* `--permission-mode auto`, unless the person or project set any permission flag.
  Claude may say that auto mode is unavailable for the account's plan or the model, and go back to its
  ordinary dialogs. `GuideGate` leaves claude's dialogs to the person, so such a tab asks about everything.
  Nothing detects it yet (FOLLOWUPS).
- *codex:* `approvalPolicy: on-request` with `approvalsReviewer: auto_review` (`GuideLaunch.codexOptions`),
  so codex's own reviewer answers and no dialog waits. Not `never`: that cannot escalate, so `npm`,
  `git push` and `gh` fail instead of being reviewed. It names no sandbox, so the control-socket grant
  (`CodexControlAccess`) still applies, and it is all or nothing: if the person or project chose any of
  approval, sandbox or reviewer in Flight Deck, all three stay theirs. A choice in the user's own
  `config.toml` is not seen, and is overridden. Below codex 0.147.0
  (`CodexVersionProbe.approvalsReviewerMinimumVersion`) the profile is left off.
- *grok, agy and OpenCode:* no such mode. `GuideGate` answers their dialogs about files, and the person those
  about commands.

**Native hooks.** Two hooks run inside the agent: `fd-guide hook ask-gate` refuses a question tool and
claude's `EnterPlanMode` (which asks the person, and then shows them a technical plan), and `stop-gate` sends back a turn that ends on an offer or a question, once, and only while the direction is
confirmed. An agent gets them only if a real turn showed that both events fire, that the answers are
obeyed and that the stop payload carries the final text and an "already continuing" flag
(`scripts/adapterprobe/hookprobe.py`; matrix rows `hooks.pretooluse.deny` and `hooks.stop.block`).

| Agent | Where the hooks are | Payload |
|---|---|---|
| claude | the pack's `hooks.json` | `ClaudeHookCodec` |
| codex | `config.hooks` of the guided thread (`CodexGuideHooks`), trusted with the `/switch-account` hook and Flight Control's pre-edit hook | claude's |
| grok | `$GROK_HOME/hooks/flightdeck-guide.json`, written when a guided tab starts (`GrokHomeFiles.installGuideHooks`) | camelCase, `GrokHookCodec` |
| agy, OpenCode | none: agy is unproven and OpenCode has no command hooks (FOLLOWUPS) | none |

Codex runs a hook in the app-server, so the guided variables are written into the command, behind a
test that the binary still exists. Codex keeps one trusted hash per hook position (its event and place in
the list) for every thread on the account, so a command that differed between two projects would have them
undo each other's trust. Nothing in it names a project:

- `FD_GUIDE_ROOT=.` is read as the thread's folder, from the hook's payload. So a thread started in a
  subfolder of its project has no native gate, only Flight Deck's.
- `FD_GUIDE_OFF` is the folder of every project's marker, and the hook looks for the thread's own folder's,
  and in a git worktree for that of the checkout it was made from.
- `FD_GUIDE_EXPLAIN` is left out; the hooks do not read it.

A worker's thread gets none of these hooks. For the same reason of trust `ask-gate` is always the second `PreToolUse` group: the first is Flight Control's pre-edit hook, or
empty (`CodexAdapter.hooksTable`). Every grok on the account loads grok's file, and `fd-guide-hook` exits before doing
anything without `FD_GUIDED=1`. A digest beside it (`hooks/.flightdeck-guide.managed`) keeps a file the
user edited or deleted as they left it. Neither is installed by a Debug build.

**The gate** (`GuideGate`, `StoreGuideGateSeams`) is Flight Deck's own layer, for every agent whatever its
hooks do. It needs only what the app already sees: the status pipeline's transitions, the transcript, and
the channels that type a message and answer a dialog. `SessionStore` reports to it from `commitStatuses`,
`.turnAborted`, `submitPrompt` and `closeSession`, and `FleetService.init` hands it the two services that
read transcripts. It acts on a person's guided tab only while the brief is `confirmed`:

- *A turn ends.* After a short pause (some records land just after the status change) it reads the
  final reply and asks `TurnJudge`. A failed turn gets one message through the text channel, opening
  with `GuideGate.followUpPrefix` (`Flight Deck guide: `), telling the agent to decide, log it with
  `fd-guide decide` and carry on. On an agent whose hooks already refused the ending, its next stop is
  clean and there is nothing to do, or it is the one line the hook asked for, a step only the person can
  do. The gate reads in the transcript that the hook spoke since the person's last message
  (`TurnOrigin.hookAskedForTheStep`) and leaves that line alone.
- *A question dialog opens.* It is dismissed, and the same message follows, since a dismissal with nothing
  said makes the agent ask again.
- *A permission dialog opens* on grok, agy or OpenCode. It is answered by the policy below. Claude's and
  codex's are not answered at all: their own reviewers decided to put it to a person, and approving what
  they flagged would defeat them.
- *It never gets in the person's way.* One redirect is sent for each message the person writes, counted
  by that message and not by turn, because agents start turns of their own and one that cannot stop
  asking would otherwise be answered for ever. A turn the person interrupted is ignored, and the tab is
  re-checked as idle with nothing queued before anything is typed. A queued message of the person's wins.
  Three denials for one message of theirs, and the dialog is theirs. The notification for a dialog the
  gate is about to answer is held a moment and posted if the tab is still waiting.

**The approval policy.** It has three answers. `CommandPolicy`'s deny rules refuse what is worth refusing, with
the reason and the safe way. `AutoApproval` approves a file when `ProjectBounds` finds it inside the tab's own
project folder or git worktree (`GuideGateSeams.workspace(of:)`, never the folder a brief was found in), and a
public `https` page. Everything else is the person's, among it secrets, hooks, CI files, what agents are told
to read, and all of `.guide/` but the brief itself: `.guide/direction.md` may be edited, since that only makes
it stale until a person confirms it. `KnownTool` holds the exact shapes of grok's, agy's and OpenCode's own
built-in tools that may be approved at all, and any other tool, key or MCP call is the person's.

**No shell command is ever approved, and the gate starts no program itself** (`testTheGateStartsNoProcess`
reads the code it runs). So in a guided grok, Gemini (agy) or OpenCode tab the person answers every shell
dialog that is not refused, `fd-guide` commands included. claude and codex have reviewers of their own and
ask rarely, so **one of those two is the agent to give a person who is not an engineer**; Settings → Projects
says so. FOLLOWUPS has why there is no list of safe commands, and what would widen this. An agent that
updates and adds a key to a tool sends that tool's dialogs to the person until its row is updated.

Probed with real agents where one was available, and still **not driven against a live agent's
dialog**. What is left, and the agents' limits, is in FOLLOWUPS, "Guided mode foundation".

## Cloud infra hosts (sub-project E)

`flightdeck infra up <name>` creates a machine in the user's own AWS or GCP account with OpenTofu,
pairs it as an ordinary host with nothing typed, and `infra down` destroys it, so every delegation
feature above works on a machine that did not exist a minute ago. Spec:
[the cloud-infra spec](superpowers/specs/2026-10-07-cloud-infra-hosts-design.md) (its "As built"
note lists where the code departs from it); plan:
[the cloud-infra plan](superpowers/plans/2026-10-07-cloud-infra-hosts.md).

**Units.**

- **HostKit** (`Packages/HostKit/Sources/HostKit/Infra/`, Foundation-only, Linux too):
  `InfraConfig` (the `[infra.<name>]` table, parsed by `DelegateConfigParser`), `Duration`
  (`30m`, `4h`, `1d`), `CostModel` (rate × duration, worst case, cap decisions, `BudgetSettings`),
  `EnrollmentPayload` (the one-time enroll file both ends read) and `IdleTracker`. HostKit's
  `Duration` shadows `Swift.Duration` in every file that imports HostKit, so a file that needs
  both writes `Swift.Duration` (or `HostKit.Duration`) at the clash site.
- **Controller** (`Sources/FlightDeck/Infra/`): `ToolPins`/`ToolResolver`/`ToolDownloader`
  (find or fetch `tofu`, `aws`, `gcloud`; find `tailscale`), `TofuRunner` and `InfraWorkdir` (one
  OpenTofu workdir per machine), `CloudInitRenderer`, `CloudAccounts` (`AWSAccount`,
  `GCPAccount`: sign-in, quota, console output, the orphan scan), `PriceCatalog`, `InfraRegistry`
  (`infra.json`) and `CostLedger` (`infra-ledger.json`, kept apart so spend history outlives a
  machine's record), `TailnetIntegration` and `HuJSONPatcher`, `InfraPreflight`, `InfraService`
  (the state machine and every operation), `Reaper`, `InfraNotifier`, `SecretRedaction`, and
  `InfraControl` (the `infra.*` requests' handler, and `run --on`'s auto-up).
- **Presets** (`Resources/Infra/presets/{aws-linux,gcp-linux}/`): bundled OpenTofu modules with
  provider lock files and `tofu test` suites on mock providers (`scripts/test-infra-presets.sh`).
  `Resources/Infra` is a folder reference, so nothing may ever be left beside a preset: the script
  tests copies under `build/`.
- **Wire** (`Sources/FleetKit/InfraControlWire.swift`): `FleetRequest.infra(InfraRequest)` and its
  frames (`infraProgress`, `infraMachine`, `infraList`, `infraDoctor`, `infraDone`). Refusals are
  `infra_*` error codes, which the CLI exits 125 on.
- **CLI** (`Sources/FlightDeckCLI/InfraCommands.swift`): `infra up|down|ls|doctor|extend`,
  `down --orphan KIND:ID`, `ls --orphans`. The CLI holds no credential, state or budget; the app
  does everything.
- **hostd**: an `enroll` subcommand and admin op, `idleSince` in `host.info`, TCP keepalive, and a
  transfer stall deadline (below).

**The path of one `infra up`.** `InfraControl` loads the repo's `[infra.<name>]` and hands it to
`InfraService.up`, which writes each state to `infra.json` *before* the step it names begins
(`planned → provisioning → enrolling → ready ⇄ idle → destroying → gone`, plus `failed` and
`orphaned`), so a crash or quit at any point leaves a record that the next launch's
`resumeAfterLaunch` adopts (it enrolled) or destroys (its enroll window passed) — never a machine
nobody knows about. In order: `InfraPreflight` (tools, config, caps and guardrails, credentials,
region and type, quota, price, name not in use by another repo or a paired host, network mode),
all before anything is created; the workdir (`infra/<name>/module/` plus
`fd.auto.tfvars.json`); a fresh `FleetDeviceKey` and a provisioning `HostRecord`; user-data from
`CloudInitRenderer`; `tofu init` then `apply -auto-approve -json`, one progress line per resource;
outputs `fd_address`/`fd_instance_id`; then up to 10 minutes for the machine's hello over the
ordinary `HostLink`, with the cloud's console output (redacted) attached to a timeout. Ctrl-C in
the CLI leaves the app creating the machine; `infra down <name>` cancels it.

**Enrollment** goes through the running hostd, never its files. `ControllerStore` reads
`controllers.json` once at start, so a second process writing it would be ignored until a
restart; instead `flightdeck-hostd enroll --file` sends `AdminRequest.enroll(payload)` over the
admin socket and `serve` adds the controller to its live store. The file is deleted once spent
or expired. A payload issued "in the future" (a fresh VM whose clock is behind the Mac's, before
NTP syncs) is `notYetValid`: `enroll` re-checks every 5 s for up to 120 s and, if the clock still
has not caught up, exits 1 **keeping** the file, because deleting it would strand a machine that
a minute's patience would have enrolled.

**cloud-init** (`CloudInitRenderer`, pure, golden-file tested). Every interpolated value is
checked against a character set that cannot leave its YAML quotes or `sh -c` string, since
user-data runs as root; the enroll line is pure-ASCII JSON (`\u`-escaping U+0085 and U+2028/9,
which YAML reads as line breaks). In order:

1. `bootcmd`, **every boot**: `iptables`/`ip6tables` reject the metadata endpoint for every uid
   but root — `169.254.169.254`, and on AWS `fd00:ec2::254`. The enrollment secret is the
   controller's long-lived PSK for this host and user-data stays readable for the machine's whole
   life, so a workload that could read it could impersonate the controller. Firewall rules do not
   survive a reboot, hence `bootcmd` and not `runcmd`.
2. AWS only, the first `runcmd`: enable the TTL timer (below), before anything that can fail.
3. Start `user@<uid>` and set `XDG_RUNTIME_DIR` (`enable-linger` returns before the user manager
   is up), install hostd with `hostd-install.sh --sha256 … --no-pair`, then `enroll` as its own
   entry, so a failing step never skips the next and the TTL covers a machine that never enrolls.
4. Tailnet mode: install Tailscale and `tailscale up` with the single-use key.

**Nothing outlives its TTL** — two independent guarantees, either alone sufficient:

- **The machine.** AWS: a systemd timer at an absolute UTC deadline with `Persistent=true`
  (a reboot clears a pending `shutdown -h +N`; a persistent timer fires at boot if the deadline
  passed while stopped), armed first, plus `instance_initiated_shutdown_behavior = "terminate"` so
  the poweroff ends billing. GCP: no on-machine timer at all — a guest poweroff only *stops* a GCE
  VM, which keeps billing its disk and halts `max_run_duration`, so a timer firing first would
  turn the guarantee into a leak; `scheduling.max_run_duration` with
  `instance_termination_action = "DELETE"` is the guarantee. Because this deadline is fixed when
  the machine boots, `infra extend` cannot move past the creation TTL (plan deviation 6).
- **The controller.** `Reaper` (below) destroys at TTL after a 10-minute warning.

**Networking.** Tailnet mode is chosen when the local `tailscale status` reports `Running` and an
OAuth client for that same tailnet is in the Keychain: each `up` mints a single-use, preauthorized,
ephemeral key tagged `tag:flightdeck-cloud` (15-minute expiry), and `fd_address` is the node's
tailnet IP from the Tailscale API. Tailnet machines still get a public IP, used for egress only:
the default VPC/network has no NAT, and cloud-init must download hostd. `aws-linux` needs the
region's default VPC and refuses at plan time without one, naming `aws ec2 create-default-vpc`
(a precondition on the lookup; AWS's own read failed later with "no matching EC2 VPC found").
Inbound stays closed (the
AWS security group has no ingress rule; GCP gets a deny-all-ingress rule). Public mode admits TCP
47410 from this Mac's `/32` only — no SSH in either mode — and the delegation link is TLS-PSK with
the enrolled key, so the open port answers no one else. The OAuth client itself is a manual
checklist plus a clipboard paste into the Keychain: probe P1 found no API that creates one.

**Re-apply never replaces a running machine.** Both presets `ignore_changes` the image (AMI /
boot image: Canonical publishes a new Noble image weekly) and the user-data (re-rendered on every
`up`), both force-new; without it, the public-IP re-apply that only moves `fd_allow_cidr` would
destroy and recreate the machine. GCP firewall, network-tag and instance names are project-global,
so GCP names carry a 12-hex owner prefix (`fd-<owner>-<name>`) and two controllers' `gpu` never
collide; GCP firewalls take no labels, so their **description** carries
`flightdeck-owner=… flightdeck-name=…` for the orphan scan.

**Ownership.** `controllerID` is a UUID minted once per state directory (`infra-controller.json`);
only its SHA-256's first 12 hex characters leave the Mac, as the `flightdeck-owner` label every
resource carries. Per state directory, so a Debug build and the Release app never list, reap or
"orphan" each other's machines.

**Tools.** `ToolResolver` takes a user's own `tofu`/`aws`/`gcloud`/`tailscale` from the login
shell's `PATH`, `/opt/homebrew/bin` or `/usr/local/bin` when its version is compatible, else a
managed copy pinned in `ToolPins.swift`: **tofu 1.8.11**, **aws 2.37.10**, **gcloud 588**. Each
download is checked against a compiled-in SHA-256 before it is unpacked; a mismatch is a hard
failure. The AWS pkg is installed per user under `~/Library/Caches/dev.flightdeck/tools/aws`, not
Application Support, because its installer refuses a path with a space. The gcloud tarball bundles
no Python and macOS's 3.9 is too old, so the resolver finds a 3.10+ one and passes it as
`CLOUDSDK_PYTHON`. Tailscale is never installed (it is a system network extension).

**`on_online`** (`[infra.<name>] on_online = "<command>"`, `InfraOnOnline.swift`). A shell command the
controller runs the first time a cloud instance reaches `ready`, at both transitions (the end of
`up`, and `markReady` when a relaunch adopts an enrolled machine), so a prewarm can use
`flightdeck run --on "$FLIGHTDECK_HOST"` before the first job does. **Once means once per instance,
at most once:** the run (`OnOnlineRun`: start, instance id, log path, then end and status) is written
to `infra.json` before the process starts, and a `ready` machine whose recorded run names its
`instanceID` never starts it again, so a crash mid-hook shows as `interrupted` and is not re-run; a
name recreated after `down` or a spot reclaim has a new instance and runs it again. The command is
copied onto the record (`onOnlineCommand`) because a relaunch has no recipe to read it from. It runs
detached (`up` and `run --on`'s auto-up never wait) as `<login shell from the passwd entry> -lc
'<command>'` in the repo that named the machine, as its own process group (`PosixOnOnlineSpawner`,
behind `OnOnlineSpawning` so tests use a fake), with the login environment plus `FLIGHTDECK_HOST`,
`FLIGHTDECK_INFRA_NAME`, `FLIGHTDECK_INFRA_REPO`, `FLIGHTDECK_INFRA_INSTANCE_ID`, `FLIGHTDECK_CLI`
(its directory first on `PATH`) and this build's `FLIGHT_DECK_CONTROL_SOCKET`. `FLIGHT_DECK_SESSION_ID`
and the caller token are removed, so its `flightdeck` is a human shell: unscoped, owning no tab. Output
goes to `infra/<name>/on-online.log` with a header and an exit trailer. There is no timeout; `down`,
the Reaper and quit send the group SIGTERM, then SIGKILL after 10 s. A non-zero exit, a signal or a
spawn failure is an `InfraNotifier` notification and `on_online: failed (…)` in `infra ls`'s
`ON_ONLINE` column; the machine stays `ready` and nothing retries. The log is removed with the
machine's work directory on `down`.

**Seeding a host's repo store** (`[infra.<name>] seed = { remote = "origin", ref = "master" }`,
either key optional; `Sources/FlightDeck/Infra/StoreSeeding.swift`, HostKit `Delegation/StoreSeed.swift`).
A fresh host's store is empty, so `sync.tips` answers nothing and the first bundle is the repo's
whole history from the Mac's uplink: 214 MB for Quarry, 2–3 minutes on Wi-Fi, five times that when
five first runs raced. With `seed`, when the machine reaches `ready` (both transitions, as
`on_online`, and before it), `InfraService.startSeed` sends `sync.seed {repoRoot, url, branch, key,
knownHosts}` over the host's TLS-PSK link. The host writes the key at 0600 in a 0700 directory under
its state root, fetches `+refs/heads/<branch>` straight into `store.git` as
`refs/fd/heads/seed-<branch>` (`GIT_SSH_COMMAND`: `-F /dev/null`, `IdentitiesOnly`, no agent,
`StrictHostKeyChecking=yes` against GitHub's published ed25519 key only, batch mode, 15 s
connect and keepalives; 15-minute bound), and deletes the key however the fetch ended. `tips`
lists that ref like any worktree's head, so the controller's next bundle is only what the remote
lacks: newer local commits and uncommitted work, as before. A store that already has a head is not
seeded (`skipped`). The fetch is full history: `StoreSeedTests` proves a seeded store passes
`receive`'s fetch and tree check and the checkout, and that the first bundle shrinks (a 1.2 MB
fixture to 81 KB); shallow is a follow-up. **Ordering:** syncs wait. `SeedGate` (shared by
`InfraService` and `DelegationService.push`, keyed by host) holds every push's `sync.tips` until
the seed ends, 5 minutes at most; on the host, a `tips` that arrives mid-seed waits on the store
lock the fetch holds. **The key** is one ed25519 key per GitHub repo, no passphrase,
`<state>/seed-keys/github.com/<owner>/<repo>/id_ed25519` (0600, directories 0700): never in the
repo, user-data (readable through IMDS and `DescribeInstanceAttribute` for the instance's life),
terraform state or a log. `flightdeck infra seed-key NAME [show|register|rotate|remove]` (the app
answers `infra.seedKey` with the public half only) prints the exact `gh repo deploy-key add … --repo
owner/repo --title flightdeck-seed-<name>` (never `--allow-write`) and the by-hand path, and runs
each GitHub step only after a yes on `/dev/tty` or `--yes`; `rotate` and `remove` find the old
GitHub entry by its key body, never by title. Changing a key is fleet-wide scope, like `infra up`;
`show` is read-only. **Never fatal:** no remote, a non-GitHub remote, no key, a host without the
`sync.seed` capability, an offline link, a refused key or a failed fetch is one log line and
`infra ls`'s `SEED` column (`running`, `seeded <commit> in Ns`, `skipped (…)`, `failed (…)`,
`interrupted`; recorded on `infra.json` as `seed`, once per instance like `on_online`), and the
host syncs in full. Without `seed` in the recipe nothing is sent, nothing waits, and no field is
written.

**Idle.** hostd's `IdleTracker` reports `idleSince` in `host.info` (nil while anything runs, and
always nil from the macOS hostd). The Reaper reaps only after it has watched the *same*
`idleSince` for the whole idle period on this Mac's clock, so a host clock running behind can
never reap early, and any activity in between restarts the count. Two hostd fixes keep a dead
peer from pinning a host busy forever: TCP keepalive on every accepted socket (60 s idle, then
probes every 15 s), and a 10-minute per-chunk deadline on transfers, which fail as
`transfer_stalled`.

**Interruption notices (spot / preemption).** The Linux hostd (0.2.0+) runs an
`InterruptionPoller` (HostKit `Infra/`): every 5 s it asks the link-local metadata server at
169.254.169.254, over a plain POSIX-socket HTTP client (`LinkLocalMetadataClient`; not URLSession,
whose Linux half would drag libcurl into the static hostd), for EC2's IMDSv2
`/latest/meta-data/spot/instance-action` (token first; 404 is "none") or GCE's
`/computeMetadata/v1/instance/preempted` (`Metadata-Flavor: Google`). Detection tries both clouds
three times, 5 s apart, and then stops for the life of the process on a machine that is neither.
A notice `{action, time, source}` (`HostInterruption`; `source` is "aws"/"gcp", `time` ISO-8601,
GCE's is "first seen + 30 s") goes to `HostServerCore.announce`, which pushes a
`{"t":"hostEvent","ev":{"kind":"interruption","interruption":{…}}}` frame to every controller
whose hello listed the `hostEvent` capability, sends the current state (notice or none) on each
such hello, and reports it as `host.info`'s `interruption`. The controller keeps it per host
(`HostService.interruptions`, held across the drop that usually follows), and
`HostProjection.row` turns it into `host ls` status **"reclaiming"** while the link is up
(detail `aws spot interruption: terminate at …`), then `offline` with detail `reclaimed (…)`.
`HostEventRelay` records a `host.changed` fleet event (the whole `WireHost` row, withheld from
peers without the `hosts` capability) for every row change, so `flightdeck tail` emits
one flat line per change, `{"host":{"name":…,"status":"reclaiming","detail":…,"interruption":{…}},"seq":N,"t":"host.changed"}`
(a `--session` tail filters them out); it folds into no snapshot.
`InfraService` mirrors the notice onto the machine's `infra.json` record (`interruption`), `infra
ls` shows STATE `reclaiming` and `--json` carries `interruption` beside the raw `state`.

**Reaper**, once a minute per machine, first destroy wins: drift (at most every 10 minutes,
`tofu plan -refresh-only` with `-lock=false`: it writes nothing, so it must never hold the state
lock a user's `down` or a re-apply needs; an instance its own timer ended is marked gone); TTL (warning 10 minutes
before); idle; budget (a warning at the threshold, separately for the per-machine cap and the
monthly cap, once each; at a cap, destroy after 5 minutes unless the cap was raised meanwhile —
`extend` cannot override it). It **claims a name** before acting, exactly as `up`/`down` do, so it
never races a user's `down`. A destroy that failed is retried with backoff 1, 5, 15, then every 30
minutes. A public-mode machine whose link stays down has its firewall re-pointed at this Mac's
current public IP — 30 s after the drop, every 3 minutes while it stays down, and on every network
path change — because the Mac moving networks is the commonest reason the link fails.

**Orphans.** `orphans()` asks each configured account for every resource carrying this
controller's owner label that `infra.json` does not know, as kind-qualified refs
(`instance:…`, `security-group:…`, `firewall:…`; a GCE instance and its firewall can share a
name). An account it could not read lands in `unreadable` with the reason, so "none" is only
ever said when every account was actually scanned. `infra doctor` includes the scan.

**Flight Deck deletes only what it created** (`ResourceProvenance`, `infra-provenance.json`).
Every change to the cloud is a saved OpenTofu plan, checked, then applied as that file: OpenTofu
refuses a saved plan whose state has moved, so what was checked is what runs. `TofuRunning` has
no other way to apply or destroy. An `up` plan may only create (an `import` block in a repo's
module would adopt someone else's resource into state, for a later destroy to delete). After the
apply, failed or not, each resource that plan created is recorded by `(cloud, type, id)`. A
destroy plan, from `down`, the `Reaper` or a rollback, must delete only recorded resources, or
nothing is deleted at all. The re-apply that moves a public machine's inbound rule may create,
and may update or delete only recorded resources. `down --orphan` deletes only a recorded
resource: the owner tag finds candidates, but anyone can set a tag. Records are never removed.
The first launch with the file seeds it from the local states of the machines `infra.json`
already lists.

**Secrets never leave in text.** `SecretRedaction` replaces `tskey-…` and any run of 64+ hex
characters (the enrollment secret) in OpenTofu output and console text before it becomes an
event, an error, a notification or an `infra.json` failure note: a failed apply's diagnostics
can quote user-data, and a boot console can echo it.

**Trust boundaries.** Cloud credentials never pass through Flight Deck: OpenTofu's providers and
the CLIs read the user's own stores (AWS profiles and SSO cache, gcloud ADC). The Keychain holds
only the Tailscale OAuth client and each machine's host key. Budgets and guardrails live in the
user's settings; a repo can ask for a machine but never raise a cap.

**Tested** by unit suites with fakes for every seam (`InfraEnvironment`: a fake `TofuRunner`,
accounts, prices, tailnet, clock), HostKit's suite on macOS and Linux, hostd's `enroll` in the
Linux container, and the presets' `tofu test` on mock providers. No test creates a cloud
resource except `scripts/test-infra-live.sh`, which refuses without `FD_INFRA_LIVE=1` and has
not yet run.

### Cloud machines in the app (Settings → Cloud, `Sources/FlightDeck/Infra/`)

`FlightDeckApp.init` builds `InfraService` eagerly, beside `HostService`, through
`InfraLive.wire`: files beside `sessions.json` (`infra.json`, `infra-ledger.json`,
`infra-prices.json`, `infra-controller.json`, `infra/` work directories, `tools/`), both clouds as
`LiveCloudAccount`s that resolve their CLI on first use (never at launch, where the login-shell
search path would block main) and read the profile/project from `CloudChoices`, a lock-guarded copy
of `Preferences.cloud` kept current by a sink. It then starts the `Reaper` and runs
`resumeAfterLaunch()`, and `makeFleetService` sets `FleetService.infra` before either socket starts.
The controller id behind the `flightdeck-owner` label is a UUID minted once into
`infra-controller.json`, not the preferences' `installID`: Debug and Release share that defaults
domain but not a state directory, so a shared id would make each build's orphan scan offer the
other's machines. Public mode's address is `checkip.amazonaws.com` (5 s), accepted only as a dotted
quad. Under `-FlightDeckResetState` the same wiring uses a scratch directory, an empty tool search
path, in-memory Tailscale secrets and no Reaper or resume.

Settings → Cloud (`CloudSettingsTab`) edits `CloudPreferences` (AWS profile from `~/.aws/config`,
GCP project, the regions the setup sheet uses, `BudgetSettings`), shows the tailnet mode and lists
machines with their §8.4 cost line and a Down button. Settings → Hosts badges a host that is an
infra machine with its rate and spend. **Set Up…** opens `CloudSetupSheet` over
`CloudSetupModel` (spec §9): every step is a live check plus its automation, and every effect
(open URL, clipboard, copy, the delegated `uname -a` of the test step) is an injected closure. The
OAuth client is created by hand (probe P1: the API cannot create one), from a two-item checklist
and Paste from Clipboard; the policy step diffs with `HuJSONPatcher` and writes with the fetched
`ETag`, falling back to copying `HuJSONPatcher.snippet` and opening the policy editor.

**A session's cloud on the wire.** A session that owns a machine that still exists shows a cloud
icon in the sidebar (Mac popover) and a cloud pane on the phone, both fed by
`WireSession.cloud` (`WireSessionCloud`: machines oldest first, the session's spend and burn
rate, its budget, this month's spend and cap). `InfraService` is not observable, so
`SessionCloudMonitor` (`FleetService.cloudMonitor`, started in `makeFleetService`; it only reads,
so it runs under a reset too) polls it every 5 s, and at once whenever an `infra.*` request or a
`run --on` auto-up finishes (`InfraService.onOperationFinished`). It does nothing on a Mac with no
machines. Spend moves every second, so the value carries a baseline (`spentUsd` at `asOf`) and a
rate (`hourlyUsd`) that a client extrapolates (`spent(at:)`, `remaining(at:)`); the pure
`SessionCloudMonitor.resend` keeps the previously recorded value unless its `structure` changed
(a machine added, gone or changing state, a budget or deadline moved, the rate changed) or the
baseline is 300 s old while money is being spent. `SessionStore.recordSessionClouds` diffs and
emits `session.cloud` (nil clears), which `FleetService` withholds from a peer that did not claim
`FleetCapability.cloud` (an older phone's decoder throws on an unknown tag). A paired phone may
send exactly `infra.ls` (no orphan scan), `infra.extend` and `infra.down` by name, answered
through the same streamed `infraProgress` frames as the CLI (`FleetService.phoneMayRequest`);
`up`, `doctor`, `budget` and an orphan `down` stay local-only (`out_of_scope`), since they create
machines on a recipe only this Mac's repos name or reach the cloud accounts directly.

## Preferences

`Sources/FlightDeck/Preferences/` holds a pure core and a SwiftUI shell over it.

The core is a declarative `FlagSpec` catalog (`ClaudeFlagCatalog`, a snapshot of
`claude --help` at 2026-08-11) plus four pure functions: `ClaudeFlagQuoting` (tokenize /
quote), `ClaudeFlagParser` (text → `FlagSet` + diagnostics), `ClaudeFlagSerializer`
(`FlagSet` → text), and `FlagSetMerge` (project over global, per flag). The invariant
`parse(serialize(x)) == x` is what makes the two-way sync between the controls and the
command field safe; it is pinned in `ClaudeFlagSerializerTests`. Two details of that
invariant are load-bearing: `ClaudeFlagSerializer.serialize` emits the **passthrough run
first, then catalog order** — a list flag consumes every following non-flag token, so a
*trailing* passthrough run would get silently absorbed into it — and `ClaudeFlagQuoting`'s
tokens carry `wasQuoted`, with the parser refusing to read a quoted token as a flag. That is
what lets a value like `--verbose` on `--system-prompt` round-trip correctly; quoting alone
cannot fix it, because the parser never sees the quotes.

`PreferencesStore` (owned by `FlightDeckApp`, constructed **before** `SessionStore` because
that store restores inline) persists to `UserDefaults` behind `PreferencesPersisting`.

Sessions do **not** share that store. `SessionStore` persists through `SessionPersisting` to
`~/Library/Application Support/Flight Deck/sessions.json` (`FileSessionPersistence`, atomic
write, one-shot migration from the old `sessions.snapshot.v1` defaults key). A Debug build uses
`~/Library/Application Support/Flight Deck (Debug)/` instead, never migrates, and refuses a
`-FlightDeckStateDir` that names the live directory: `restore()` resumes an agent for every
session it reads, so a Debug build that reads the live file forks the whole fleet
(`FileSessionPersistence.defaultDirectory(debug:)`). The split is
deliberate: `defaults delete <domain>` is a routine debugging gesture that used to take the
whole session graph with it, `cfprefsd` coalesces writes so a `SIGKILL` could drop the last
one, and the snapshot grows with sessions × projects. Preferences have none of those
properties, so they stay where they belong.
`SessionStore.insertSession` reads it once per session at creation: preferences configure
*new* sessions and never reconfigure a running one.

Project overrides are keyed by standardized path in `Preferences.projectFlags`, not held on
`Repo` — closing a project (`SessionStore.closeProject`) removes its `Repo` outright, and an
override must outlive that so it is still there if the same path is reopened later.

Every agent's options are one `AgentOptions` arm — claude's `FlagSet`, codex's
`CodexThreadOptions`, grok's `GrokOptions` (model, effort), gemini's `GeminiOptions` (model,
`--mode`), OpenCode's `OpenCodeOptions` (`provider/model`, OpenCode agent; sent in the body that
creates the session, edited in `OpenCodeOptionsForm`) — held on its row in Settings → Agents and per project, and resolved for every launch
and resume by `PreferencesStore.resolvedOptions`, which merges a project's fields over the
global row's (a nil field inherits). `AgentOptionsPane` picks each agent's editor; grok and gemini
share `TabModelOptionsForm`, whose model menu is planning's detection
(`IntakeService.detectedModels`, the `grok models`/`agy models` run at launch) rather than a probe
of its own. Detection re-runs on the Rounds editor's "Check again" (shown beside a sign-in note)
and when the app becomes active while an agent is signed out, at most once a minute
(`IntakeService.recheckAgents`/`appDidBecomeActive`); concurrent requests join one run, and a
role whose agent drops out keeps it, labelled "(unavailable)". A routed launch (`SessionStore.launchOptions`) lays the task's overrides on top of the
same resolved value through `GrokLaunchOverrides`/`GeminiLaunchOverrides`, so a hand-picked and a
routed model are one setting.

Codex’s editor exposes model, reasoning effort (including custom model-advertised levels),
reasoning summary, response detail, sandbox, approval, web search, workspace network access,
additional writable directories, developer instructions and a model-instructions file. Empty
controls inherit Codex’s configuration. Overrides go to both `thread/start` and the interactive
`codex resume` command, with TOML literals shell quoted as individual arguments. Project fields
inherit independently, including an explicit network-access denial. Claude and Codex share
`AgentStartupSection`, editing the same app-wide auto-resume preference.

Codex 0.163+ uses the managed per-account daemon's private Unix WebSocket. Flight Deck
and the native `codex --remote unix://… resume <id>` terminal share the same live thread.
`CodexNativeDialogs` tracks server requests independently of the rollout and forwards their
exact decision choices, question ids, permission scopes and MCP forms/URLs to the phone.
Responses use native request ids; offers include a connection generation so stale phone
answers cannot match ids reused after reconnect. File approvals include their change preview,
recovered from the loaded thread after reconnect before approval is offered. Subagent requests
are routed to their root, recovering ancestry from thread metadata when needed.

The daemon survives app restarts. An unexpected observer disconnect retries without restarting
the terminal and rejoins each attached thread to recover pending dialogs. Native observation
starts after the initialization handshake and includes tabs attached before it completed.
Every five seconds, a bounded metadata read reconciles missed activity notifications; it
joins only threads already loaded in the shared daemon, leaving standalone writer locks alone.
Older Codex builds
retain the standalone transport. Rollout watchers still supply transcript history, errors and
turn completion. `CodexScreenPrompt` supplies phone menus and waiting status for local numbered
TUI dialogs, including trust prompts. It reads existing surfaces only and revalidates the
screen identity before answering. Hardware verification and unknown dialog shapes remain on
the Mac rather than inventing an answer. The phone supports secret fields and explicit links;
closed decision lists never acquire a free-text approval alternative.

`CodexSubagentCounts` maintains spawned ancestry and active descendants from native thread
and collaboration-item notifications. The native status poll also pages through
`thread/list(ancestorThreadId, sourceKinds: [subAgent])`, without loading children or reading
their histories. A full snapshot reconciles missed events; a failed or partial query keeps
the last count, and newer live events win over an older snapshot. `AgentEvent.subagentCount`
feeds the existing sidebar, background-work and phone wire behavior. Joining tabs replay
the current count, and Codex's shared summary uses the same singular/plural text as Claude.

Unknown flags are preserved verbatim in `FlagSet.passthrough` and warned about rather than
rejected, so a `claude` release that adds a flag does not make the field lossy.

## Index Service (`Packages/FlightIndex/`, `fdindex`)

The machine-wide code index. One `fdindex daemon` per machine owns every index: it parses with
tree-sitter, keeps facts in SQLite keyed by git blob, builds the import/call graph in memory, and
answers every session, so two agents (or a Codex run on a box with no app) see the same code the
same way. It is a Rust crate, **never in the Xcode project**; the app build only runs
`scripts/build-fdindex.sh` (cargo `--release`, arm64, incremental) and embeds the result.

- **Daemon and socket.** Newline-delimited JSON over a Unix socket, mode 0600, `v`/`id`/`cwd`/`seq`/
  `tool`/`args` in, `ok`/`text`/`error`/`state` out. One daemon per store: a pidfile `flock`, so
  a second one exits cleanly. Clients start it detached when it is absent. Wire protocol and tools:
  `docs/superpowers/specs/2026-11-01-index-tool-contract.md`.
- **Store.** `~/Library/Application Support/FlightDeck/index/` on macOS (`$XDG_DATA_HOME/flightdeck/
  index` on Linux): `fdindex.sock`, `daemon.pid`, `daemon.log`, `launchd.log`, and one `.db` per
  repository. `--store`, `--socket`, `FLIGHTDECK_INDEX_DIR` and `FLIGHTDECK_INDEX_SOCKET` move it,
  which gives a fully separate daemon (tests and scratch runs). Facts are derived data: any `.db`
  can be deleted and is rebuilt from git. A blob's facts (symbols, imports, references, type
  relations and the Swift type facts) are one columnar, zstd-compressed chunk (`src/chunk.rs`); a
  changed layout bumps the schema version, which rebuilds the file.
- **Clients.** `fdindex <tool>` is the CLI. `fdindex mcp` is the stdio MCP shim: it holds no index,
  sends its launch directory as `cwd` on every call, reconnects when the daemon restarts, and
  answers `state: UNAVAILABLE` when it cannot reach or start the daemon. Started as `qartez`
  (a symlink, installed at switch-over) it is the qartez alias with the same tool names.
  The tool list is the 19 first-cut tools under their qartez names plus one `qartez_analyze`, whose
  `report` enum selects the analysis tier (`unused`, `cochange`, `context`, `hierarchy`,
  `diff_impact`, `hotspots`; `src/tools/analyze.rs`) and whose `report=help` documents the
  per-report parameters on demand. Every listed schema costs every session context, so the tier is
  one small schema instead of qartez's tool per analysis, and the schemas carry no JSON-schema
  boilerplate: 9,814 tokens per session before the tier, 8,155 with it (tool contract, "Analysis
  tier").
  `--no-start` (or `FLIGHTDECK_INDEX_NO_START`) forbids starting the daemon for every client verb.
  **Codex needs the socket allowed.** Under `codex exec -s read-only` or `-s workspace-write` the
  macOS seatbelt refuses `connect()` to a Unix socket with EPERM (measured). A client that gets
  `PermissionDenied` does not spawn a daemon (it would die in the same sandbox); it answers
  `state: UNAVAILABLE` with `cannot connect to <socket>: Operation not permitted - a sandbox is
  blocking Unix sockets (for Codex: -s workspace-write -c sandbox_workspace_write.network_access=true,
  or run outside the sandbox); fall back to rg`. `fdindex guard` still allows. With that flag the
  same call answers from the daemon (verified).
- **Working-set ordering (`near`, `src/near.rs`).** The service remembers the last 8 files each
  worktree read or outlined and passes them, after the worktree's changed files, as the default
  seed set (`Ctx::recent`). `find`, `grep`, `refs` and `calls` order their rows by graph distance
  from it; `impact` orders its two capped lists by it but never its ranked importer/co-change
  interleave, even when `near` is explicit. Each default was set from paired eval runs with
  leak-free seeds (`examples/eval_near.rs`; numbers in the tool contract, "near").
- **Freshness.** A request sees every edit made before it, by whatever tool, because it looks at
  the file system itself: the daemon keeps each active worktree's view and, per request, `stat`s
  every indexed file and every non-ignored directory (~2 ms on tessera, against 14 to 20 ms for the
  `git status` it replaced), re-reads only what changed and asks git about new paths only. Racy
  timestamps (ctime within 2 s) are re-read, as git does. HEAD is compared with the commit the
  view was built on (two small file reads) and a move, a changed ignore file, a bulk change or a
  worktree idle for 6 h (`--watch-hours`) is read in full with `git status`. `--no-watch` makes
  every request do that. File *events* are deliberately not on this path: an FSEvents cookie
  barrier was built first and measured unsound (4 misses in 115,000 external writes, an event
  delivered after a cookie written after it); the numbers are in `src/sweep.rs`. Events do run
  the ref watcher (macOS, one FSEvents stream over every known repository's common dir): a
  commit, checkout or rebase re-reads the branch heads and prepares the new base tree of each kept
  worktree before anyone asks (listing derived from the old tree with `git diff-tree`, only unseen
  blobs parsed). On Linux the same watcher runs on inotify (`src/watch/inotify.rs`), which
  watches single directories, so each repository costs one watch per directory that can hold a
  ref it acts on: the common dir, `refs`, every directory under `refs/heads`, `worktrees` and each
  `worktrees/<name>` (tags and remote-tracking refs are not watched; a fresh clone is 3 watches).
  New branch folders are watched as their creation is read. At most 256 watches per repository
  and 8,192 (or a quarter of `max_user_watches`) in all; a folder past the bound is a late
  warm-up, never a wrong answer. Measured in a Debian container on an 80-commit clone of this
  repository (2,647 files, 883 differing between the two commits checked out): the first query
  after a checkout (4 s after it) took 34 to 92 ms without the watcher and 5 to 13 ms with it once
  both commits had been seen, and 874 to 955 against 438 to 475 ms for the first checkout of the
  older commit (two runs each); an idle daemon used at most one CPU tick in 30 s either way (load
  average 75 to 310 on a shared machine).
- **Retention.** A blob's facts live while a tree of a live worktree's HEAD, an overlay or a branch
  head names the blob; every view a request answers from is recorded in the store, which is what
  makes it a root. The daemon collects hourly, after a worktree's directory disappears (noticed
  by a stat per known worktree every 5 s), and on `fdindex gc [--now]`: roots, then orphan facts
  2000 at a time with the writer released between chunks, then free pages 256 at a time and a WAL
  truncate. A repository whose common dir is gone has its database deleted. `fdindex status`
  reports the last collection, bytes reclaimed and free pages.
- **Trigram index.** `grep search_bodies=true worktrees=…` narrows the blobs it reads with a
  blob-keyed trigram index per repository (`src/trigram/`, Cox's design): dense `u32` ordinals per
  committed blob, ASCII-folded trigram postings (delta varints or a Roaring bitmap, whichever is
  smaller) in immutable memory-mapped segment files in `<repo>.tri/` beside the `.db`, new blobs
  appended as delta segments by a background writer (`git cat-file`) and merged into one base past
  eight segments, per-commit ordinal arrays and Roaring bitmaps in memory, and a `regex-syntax` HIR
  planner. The plan is a necessary condition, so candidates are verified by the same matcher and
  the rows never change; overlay files and blobs not yet indexed are always read. A blob's trigrams
  never go stale, so there is nothing to invalidate; the directory is deleted with its database.
  Measured on tessera (108 worktrees, 9,459 distinct blobs, 209 MB): 22.1 MB of index, built in
  10 to 15 s at load 230 to 550.
- **Memory.** `fdindex daemon --memory-mb N` (default 1536) is a target for the process's RSS. What
  the daemon can free is heap, and RSS follows it only loosely on macOS (about 1.2 times the heap
  plus 130 to 190 MB that is not graphs; freed pages stay resident until the kernel wants them,
  and neither `malloc_zone_pressure_relief` nor mimalloc's `mi_collect` gave any back in
  measurement), so the target becomes a limit on live heap, counted by the global allocator
  (`src/alloc.rs`; `status` shows `heap_bytes` and the peak). Over the limit, idle graphs are
  evicted least recently used first, then the kept views of idle worktrees; graphs a request holds
  are never evicted (that frees nothing). The graph budget (`--graph-budget-mb`, estimated size of
  cached graphs) defaults to the same allowance, and passing it alone raises the target to fit.
  At most four graph builds run at once, after evicting to leave room for the last one's size:
  thirty clients on cold worktrees used to build thirty graphs together and peak 700 MB above
  what stayed live. On tessera with about 90 worktrees queried in turn: 1.8 GB RSS under the old
  1.5 GB budget, 1.43 GB under the new default; with 30 busy clients 2.6 GB became 1.66 GB (the
  contract spec has the table, and the latency price of a smaller cache).
- **Mutators across linked views.** A rename, move, safe_delete or rename_file whose symbol or
  file another view uses (`formula-editor` importing `tessera/designer/src` through `elm.json`)
  is refused unless the agent names those views in `views`; then each named view's share is
  planned from the sites `links::Views` finds there (`src/tools/mutate/external.rs`), the write
  gates of every view involved are taken sorted by path before the first look (so two such
  mutators cannot deadlock), every file of every view is written by one
  `edit::apply_change_sets` (all or none, with rollback across views), and every view is
  re-indexed before the answer (`src/service/xview.rs`). A view the agent did not name is never
  written.
- **Shared blocks.** The graphs of one repository share each file's resolution (imports,
  reference targets, file edges) as an `Arc` block, hash-consed by content in a per-repository
  table (`src/graph/blocks.rs`), with file indices from a per-repository numbering so that blocks
  of nearby commits compare equal. Per graph remain the block pointers, sorted-array name and
  incoming indexes (`src/graph/compact.rs`) and PageRank. 44 cached tessera graphs: 1.81 GB RSS
  before, 0.81 GB after.
- **Per-graph tool tables.** What a tool would otherwise derive from the whole graph on every call
  is built on first use and kept with the graph, dropped by `finalize` with everything else it
  derives: the BM25 word index, the personalized-PageRank adjacency, and `impact`'s tables
  (`src/tools/impact_index.rs`): source keys and test subjects by language for the tests group,
  and each seed's co-change partners among the view's files, memoised against the repository's
  co-change at its HEAD (itself computed once per repository and HEAD). On tessera the `impact` tool
  went from 1.5 / 2.3 ms to 0.45 / 1.2 ms (TS / Elm file, p50 in the daemon) with its output byte
  for byte the same over 63 answers.
- **Result order.** Every list tool ranks its rows before a cap cuts them (the contract's "Rank,
  then cut"). `grep`'s prefix rows (`src/tools/grep_order.rs`) put a file named after the query
  first (exact stem, then stem prefix, case-insensitive), then file PageRank; a `near` seed set
  reorders on top. Measured per term on 200 + 200 commits, File@1/5/10 went from 3.0/5.7/10.7 to
  7.0/8.6/13.0 (flight-deck) and 3.5/8.3/13.2 to 8.5/9.4/14.1 (tessera).
- **Guard.** `fdindex guard` (the PreToolUse hook) asks the daemon for the edited file's PageRank
  and blast radius. The blast radius takes in dependent views (repositories whose manifests link
  into the file's) only when the engine already holds their graphs (`Engine::held_graph`, a cache
  lookup): the hook never builds, loads or reads git for them, so its latency does not depend on
  who links in.
- **Overlay layers.** A dirty worktree's graph (`with_changes` on its base commit's) shares more
  than blocks: its name and incoming-reference indexes are *layers* over the base's, holding only
  the entries of the files whose facts (names) or resolution (incoming) differ and masking the
  base's entries for those files; a lookup merges the two runs by file, so answers and their order
  are a flat index's. One level only (never a layer over a layer), and past a quarter of the files
  masked the index is flat again. The path index, the resolver's path set, importers,
  ref-dependents and Elm module table are the base's own `Arc`s when they came out equal (the path
  index and path set whenever no path was added or removed). `fingerprint` covers the indexes, so
  every overlay-equals-full-rebuild test checks them. Exact live heap per dirty tessera overlay
  graph: 6.5 MB before, 1.1 MB after a body edit and 2.3 MB after one that adds a file (what is
  left is the file table and PageRank).
- **Compact kept views.** A kept view's base index (`refresh::BaseIndex`) and stat snapshot
  (`sweep::Snapshot`) search the commit's shared listing (`src/listing.rs`, binary search, with a
  sorted permutation only for a listing not already in byte order) instead of copying every path
  into maps of their own; the snapshot keeps a 40-byte stat per base file by position and a map
  only for files outside the base tree. 1.24 MB a tessera worktree before, 0.17 MB after.
- **Package views.** A reference into a dependency resolves to a symbol of that package version
  (`src/pkgview.rs`), never ranked and never a file edge: Elm from `docs.json` under `ELM_HOME`
  (`src/graph/elm_pkg.rs`), TypeScript and JavaScript from the declaration files of
  `node_modules` and `@types` (`src/pkgview/npm.rs`, `src/graph/ecma_pkg.rs`). Package files are
  only read, parsed once per process per package version and file, and shared by every view.
  On tessera they took TypeScript unresolved references from 57,858 to 38,194 and JavaScript from
  25,997 to 22,269; the process-wide npm caches hold about 18 MB for it.
- **Package views.** A reference into a dependency resolves to a symbol of that package version,
  read from the package manager's cache and never written: Elm's `docs.json` under `~/.elm`
  (`src/pkgview.rs`), Rust crates of `Cargo.lock` from `~/.cargo/registry/src` and std/core/alloc
  from the rust-src component, each crate's `pub` surface parsed with tree-sitter on first use
  (`src/pkgview/cargo.rs`). One copy per process, shared by every graph; a package reference has
  no target, so it adds no edge, rank or rename site (`src/graph/elm_pkg.rs`,
  `src/graph/rust_pkg.rs`). On tessera Rust unresolved references went from 23,481 to 11,425 and
  on this repository from 23,843 to 13,405 (nearly all of the rest are method calls,
  which need the receiver's type). Loading std, core and alloc used to cost about two CPU seconds
  once per daemon (and 150 MB of transient memory), nearly all of it core's `stdarch` intrinsics:
  15,800 of core's 21,600 names, pulled in by a `#[path]` outside core's source directory. A
  module reached that way is built as a view of its own on the first lookup into it (under the
  same module paths), function bodies are blanked before parsing (a view holds names and
  signatures), and a first graph build reads in parallel the crates its Rust files name, the npm
  modules its TypeScript files import and the Elixir project, instead of one file at a time
  (`preload_*` in `src/graph/`; the Elixir preload covers the project of every directory with
  an Elixir file, so resolution never loads one). After the preload a first build resolves its
  files in parallel (`resolve_all` in `src/graph.rs`): `resolve_file` only reads, a chunk of
  files resolves at a time on a pool of its own (half the cores, so other clients' reads on the global pool are not queued behind a build), and each chunk's results are interned in file order, so the graph is
  the serial one (`tests/parallel_resolve.rs` pins it, order included). The package loads that
  spawn tasks of their own run outside every lock, and a package view is parsed once per process
  and read after. `FD_INDEX_SERIAL_RESOLVE=1` forces the serial pass. The crates a repository
  reaches take about 10 to 16 MB of heap.
- **Package views.** A reference into a dependency resolves to a symbol of that package version
  (`Confidence::Package`, no target, never ranked), read only from what is already on disk and
  parsed once per process: Elm from `$ELM_HOME`'s `docs.json` (`src/pkgview.rs`); Elixir's
  standard library from the installed release's `.beam` files (EEP-48 `Docs` chunk, else the
  export table) and Mix dependencies at their `mix.lock` versions from `deps/` sources plus a
  matching `_build` (`src/hexview/`). Elixir `use` is followed into `__using__` (and ExUnit's
  `using do`): what it imports and aliases reach the using file (`src/graph/elixir_pkg.rs`). On
  tessera, Elixir unresolved references went from 31,883 to 958.
- **Package views.** References into a dependency bind to the dependency's own declaration
  (`Confidence::Package`, never ranked, no file edge): Elm packages from `~/.elm` (`src/pkgview.rs`)
  and, for Swift, the active Apple SDK (`src/pkgview_swift/`, `src/graph/swift_pkg.rs`), read from
  each module's `.swiftinterface` and its framework headers plus API notes, once per process and
  SDK version (59 modules for flight-deck: 0.3 s CPU, 14 to 29 MB RSS; a full graph then takes
  1.4 s CPU instead of 1.0 s). On flight-deck the SDK views took Swift's unresolved references
  from 134,317 to 35,400 at 0.995 precision against the Xcode index store;
  `swift-symbolgraph-extract` would be exact but took 113 s and 1.2 GB for Foundation alone. `src/indexstore.rs` reads that index store (libIndexStore, `dlopen`ed) as a precise layer
  and as the answer key `examples/swiftres.rs` scores the heuristics with.
- **Package cache.** What parsing a package produced is kept in `packages.fdpkg` beside the
  repositories' databases (`src/pkgstore.rs`), so a daemon restart, or a second repository that
  names the same crate, npm package, Mix dependency or SDK module, decodes it instead of parsing it
  with tree-sitter again. The file is separate from the per-repository stores on purpose: a package
  belongs to no repository (a crate would otherwise be stored once per repository), and the
  repositories' `SCHEMA_VERSION` (5) stays as it is, since nothing was added to their tables; the
  cache has a schema version of its own, and a file that is of another one, not a database or
  corrupt is deleted and rebuilt (a busy one is left alone). One table, `pkg(kind, key,
  parser_version, fingerprint, used_at, data)`; `data` is a zstd-compressed payload of varints,
  interned strings and a symbol table (symbols shared in memory stay shared after decoding), which
  each ecosystem writes next to its extractor (`persist.rs` in `pkgview/cargo`, `pkgview/npm`,
  `pkgview`, `hexview`, `pkgview_swift`). What a unit is, and what it is valid for: a **Rust crate**
  is its linked view (module tree, items, re-exports, members, detached modules), valid for the
  path, size and mtime of every file the build read, and keyed by name, version, root file and the
  dependency names it was built with; an **npm declaration file** is its parsed scopes, keyed by a
  digest of its text and module name (content-addressed, so one file under any path, version or
  repository is one entry); an **Elixir application** is its modules and `use` imports, valid for
  the stat of everything under its `lib/` or `ebin/`; a **Swift SDK module** is its surface, valid
  for the stat of its `.swiftinterface` and framework headers; an **Elm package** is its
  `docs.json` modules, valid for that file's stat. A hit that does not decode, or a fingerprint or
  `PARSER_VERSION` that differs, is a miss and the rebuilt unit replaces the entry, so the cache
  can only make a start faster, never change an answer (unresolved references per language on
  tessera and flight-deck, and the eval's File@1/5/10 on both, are identical with it cold, warm
  and off). A change to what any extractor records must bump `pkgstore::PARSER_VERSION`.
  Retention: a read refreshes an entry's `used_at` (at most once a day); the retention pass drops
  entries unread for 30 days and those of another parser version (`fdindex gc`, reported as
  `packages_dropped`), which is how a package no live repository's view reaches, or a replaced
  crate version, leaves. Measured on tessera (load average 70 to 85, five runs each, the daemon's
  CPU seconds being the figure that survives the load): the first query after a daemon restart on a
  warm store costs 3.57 s of CPU before and 1.92 s after (wall 1.76 s median before, 1.02 s after;
  flight-deck, which also has the Swift SDK: 3.02 to 1.70 s CPU, 2.82 to 1.86 s wall), the
  resident set after it is 147 MB where it was 182 MB (the parse's transient memory is never allocated), and a first query
  on a fresh store is as before (10.9 and 11.1 s CPU, 1.00 and 1.03 s wall). Parsing the 26 crates,
  505 declaration files, 53 Elixir applications and 38 Elm packages of tessera took 3.1 s of CPU
  summed over the preload threads and decoding them takes 0.17 s; the 91 SDK modules of
  flight-deck take 0.59 s and 0.03 s. The file holds 1.7 MB of payload for either repository
  (2.4 MB on disk with its log; tessera's store 9.6 -> 11.9 MB), the cost of a first build rises
  by about 0.2 s of CPU for encoding and writing. **Memory.** Package views were not counted
  anywhere. Each ecosystem now estimates the heap of the views it holds when it makes or loads
  one (struct sizes and string lengths; within 4% of the allocator's live bytes for 17 real crates,
  1.00 for the Elixir standard library, 0.77 to 0.95 for Elm and Swift modules, 0.99 to 1.08 for
  npm), `fdindex status` shows it on the memory line (`heap 99.5 MB, of which package views 31.1
  MB`, from `graphs.pkg_bytes`) and per kind on a `packages:` line with what this process loaded
  and parsed, and the graph budget is charged for it (the views are never evicted, so `graphs +
  package views` is what is compared with the budget). Charging it changed nothing in the 85
  worktree sweep (RSS 1.40 GB, 10 to 11 evictions either way), where the live-heap limit is what
  binds.
- **Links.** A manifest that names a directory outside the repository (`elm.json` source
  directories, Cargo and mix path dependencies, `package.json` `file:`/`link:` and workspaces,
  tsconfig `paths`) links the worktree there (`src/links.rs`, discovery and cross-view queries).
  Imports through those manifests resolve in `src/resolve/links.rs`: a Cargo crate name, an npm
  package name, a tsconfig alias or an Elixir module of a path dependency lands on a file, inside
  the view (workspace packages) or as an `External` path that `links::Views` follows into the
  linked view for `refs`, `calls`, `deps` and `impact`. `stats` counts what crosses each link.
- **Facts from a peer.** `fdindex daemon --peer-socket PATH` fetches the facts of the blobs a
  build lacks from another daemon before parsing them (spec §7 item 3, `src/peer/`). Facts are
  keyed by blob id, language and parser version, so they are valid on any machine with the same
  parser. The peer's socket takes a `peer_facts` request line and then carries binary frames:
  the asker's wanted keys, the holder's fact chunks with reference names renumbered into a table
  scoped to the connection (store name ids mean nothing outside their file), and a done count.
  The holder answers from any repository database in its store; a missing key, a dead peer or a
  broken stream only means those blobs are parsed. On tessera master a second daemon fetched all
  2,960 blobs in 0.40 to 0.52 s against 1.18 to 1.71 s of parsing, 0.6 s of CPU on both ends
  against 6.3 s, 3.7 MB moved, and its store came out byte-identical. The frames are an opaque
  byte stream, so a HostKit link carries them by piping a `ChannelMux` channel to the host
  daemon's socket as `port.open` pipes one to a TCP port (not wired yet).
- **Supervision.** `fdindex service install` writes a launchd user agent (a systemd user unit on
  Linux) that runs `fdindex daemon` at login and restarts it after a crash. Nothing here needs the
  Flight Deck app; without the unit, the first client starts the daemon. The systemd path has run
  under a real user manager (Debian trixie container, systemd as PID 1, a lingering user):
  install, the `$XDG_RUNTIME_DIR/fdindex.sock` default socket, a query with `--no-start`, a
  SIGKILL restarted within `RestartSec`, `stop` staying stopped, `start`, a second install left
  alone, and uninstall leaving no unit, socket or process.
- **Test runner.** `Packages/FlightIndex/scripts/test.sh` runs the suite under `cargo nextest run`
  when cargo-nextest is installed and under `cargo test` otherwise (`cargo test` keeps working).
  nextest runs every test in its own process, all in parallel, so the wall time is the longest
  tests instead of the sum of 52 binaries run one after another (about 45 s against 100 s warm on
  an M5 Max). Because a process per test repeats per-process work, `.config/nextest.toml` has a
  setup script that points `RUST_SRC_PATH` at a stub rust-src, so a test does not parse the real
  std (6 s) each time; `rust_packages` supplies its own fixtures. The profile `no-macos-watcher`
  drops the six tests that need the macOS ref watcher, for Linux hosts without it.
- **Linux.** `scripts/test-fdindex-linux.sh` runs the tests (nextest, as above) and `cargo clippy --all-targets` in
  `rust:1.96.0-slim-trixie` as an ordinary user (two tests rely on permission bits that root
  ignores); all 476 tests pass there. The Linux hostd release
  tarball (`scripts/build-hostd-linux.sh`) carries `fdindex` beside `flightdeck-hostd`, built in
  `rust:1.96.0-slim-bookworm` (glibc 2.36, older than hostd's noble); `hostd-install.sh` installs
  it to `~/.local/bin/fdindex` and does not start it, and `scripts/test-hostd-install.sh` runs a
  query through it on Ubuntu 24.04.
- **`flightdeck index …`.** A verb of the `flightdeck` CLI (`Sources/FlightDeckCLI/IndexCommand.swift`)
  that `exec`s `fdindex` with the rest of the line. Local like `provider check`: no control socket,
  works with the app closed. `fdindex` is `$FLIGHTDECK_FDINDEX`, else `Contents/MacOS/fdindex`
  beside `flightdeck`, else `PATH`.
- **Settings → Hosting → Code Index** (`Sources/FlightDeck/CodeIndex/`). The app is one more
  client: `IndexDaemonClient` sends `status` (no `v`, so a newer daemon still answers) over the
  default socket (`$FLIGHTDECK_INDEX_SOCKET`, else `$FLIGHTDECK_INDEX_DIR` or
  `~/Library/Application Support/FlightDeck/index`, plus `/fdindex.sock`, as `Paths::new`) and
  decodes the fields it shows from `data`: running or not, version, pid and uptime, `rss_bytes`
  against `memory_target`, the views, the builds in progress, the store size (sum of `stores`)
  and `last_error`. Every field is optional, so an older daemon costs a line, not the section.
  `IndexStatusModel` does each blocking socket call (3 s deadline) on a detached task and
  publishes on the main actor, polled every 2 s only while the tab is on screen, like the hostd
  admin poll beside it; it never starts the daemon (no socket reads "not running", which is not
  an error). **Restart Index** runs the bundled `Contents/MacOS/fdindex service restart` (stop
  over the socket, then `launchctl kickstart` when the unit is installed, or a daemon of its own
  when not); a read started before the restart cannot overwrite the read-back after it (a
  generation counter). Without a bundled binary it can only send `shutdown`, and says the next
  agent query starts the daemon again, because the unit restarts only after a failure. A UITest
  reset launch and every test get `IndexStatusModel.inert()`: a socket nothing listens on and a
  restarter that does nothing. Measured on a scratch daemon with two views at load 72-154: a
  `status` round trip from Python 2.4-3.5 ms median, from the Swift client with decoding 2.8 ms
  median; the reply is about 2.2 KB.

## Vendored layout (git-ignored build inputs/outputs)

- `vendor/ghostty` — submodule, pinned **v1.3.1** (`332b2ae`), pristine (never modified).
- `vendor/ghostty-artifacts/GhosttyKit.xcframework` — build output of `scripts/build-libghostty.sh`.
- `vendor/.zig-toolchain/` — Zig 0.15.2 (auto-downloaded by the build script).
- `vendor/.build-shim/` — the `xcrun` SDK shim (recreated by the build script).
- `vendor/boringssl` — submodule, pinned to tag **0.20250114.0**, pristine (never modified).
- `vendor/boringssl-artifacts/BoringSSL.xcframework` — build output of
  `scripts/build-boringssl.sh`; same shape as `ghostty-artifacts`, built from the submodule
  rather than committed after an earlier attempt (54 MB) was reverted — see docs/FOLLOWUPS.md.
- `vendor/fdindex-artifacts/fdindex` — build output of `scripts/build-fdindex.sh` (cargo release of
  `Packages/FlightIndex`); the FlightDeck target's pre-build script writes it and a Copy Files phase
  signs it into `Contents/MacOS/fdindex`.

## Sidebar structure

`SessionSidebar` renders one flat `List(selection:) { ForEach(store.sidebarRows) { … } }` rather
than a `List` of per-project `Section`s. `SidebarRow` (`.project`, `.session`, and `.empty` for
an expanded project with no sessions) is what gets flattened: `.onMove` is not supported on a
`ForEach` that yields `Section`s, and flattening is what lets one drag gesture reorder both
projects and sessions instead of needing a second, hand-rolled `.draggable`/`.dropDestination`
mechanism just for project drags. `ProjectHeaderRow` draws the chevron, name, and (when
collapsed) the project's tally in place of the system group header a `Section`
would have drawn, so nothing about the on-screen result actually needed `Section` to begin with.

**What a closed project says** is `ProjectTally` (FleetKit), on the Mac and the phone alike: unread,
working, and an orange needs-you badge (waiting tabs, tabs stopped on an error, plans, stopped
swarms), each absent at zero. Each tab lands in one bucket. A swarm's agents are never counted
unread, and a stopped swarm is not counted beside a plan that already needs you. The session count,
background commands and swarm progress are left out of the row: the Mac says them on hover, VoiceOver
reads the counts. The phone draws no swarm card under a closed project; press and hold its header to
pause or resume each swarm. A closed intake row draws the same tally of its own sessions.

A header click collapses only on the chevron's side of the row: `SidebarInputMonitor` decides
it after the press, and `SidebarClickIntent.inChevronZone` is everything left of the project
name, measured from the row's cell view (`SidebarInputMonitor.contentLeadingX`), not from the
`NSTableRowView`. The two differ by 10pt on macOS 14/15, where the row view starts at the window
edge; measuring from the row edge left only the glyph clickable there. A click right of the
zone selects the project. Every toggle made in the sidebar (chevron, context menu, ← and →), of a project or an
intake's group, slides its rows through `SidebarRowSlide`. `withAnimation` does not do it: SwiftUI's
`List` gives the table's row inserts and removals no animation, so the helper applies the change at
once and then moves the row layers from where they were. A change from elsewhere (the phone, a tab
opened in a collapsed project) is not animated.

A rename field and the terminal compete for focus when the row menu renames a row that was not
selected: the selection change re-parents that row's terminal, and `TerminalPane` normally hands
a re-parented surface focus. It skips that when the selected session is the one being renamed
(`TerminalPane.claimsFocusOnReparent`), because the field's focus loss commits it and closes it.

`SidebarReorder.apply` holds the whole reorder policy — what a drag of a given row may legally
move to, and what it does to the projects it passes over — as a pure function over
`[Repo]`/`[SidebarRow]`/index set, so it is unit-tested without instantiating any SwiftUI.
`SessionStore.moveSidebarRows(fromOffsets:toOffset:)` is the `.onMove` target and only applies
the result.

A project's lifetime is explicit, not derived: a `Repo` appears when added
(`SessionStore.addProject`) or when a session lands in it (`moveSession`), and is removed only
by `SessionStore.closeProject`, which closes each child session through `closeSession` and then
drops the `Repo`. `closeSession` no longer prunes an emptied project on its own — an emptied
project stays in the sidebar until its own close button removes it. That settles a
disagreement the two methods used to have: `closeSession` used to prune an emptied project while
`moveSession` always deliberately left one standing; both now agree that an empty project does
not vanish by itself. The close button itself is not immediate: `ProjectCloseCoordinator` asks
`ProjectCloseConfirmer` (a real `NSAlert` in production, behind a protocol seam for tests) to
confirm whenever a project holds more than one session, unless the user has suppressed that
prompt.

Project order and collapsed state (`Repo.isCollapsed`, toggled by `SessionStore.setCollapsed`)
survive a relaunch through `SessionSnapshot.projects: [Project]?` — each entry is a path plus
`isCollapsed`. It is optional for the reason `Entry.pinnedConversationID` is: a non-optional
field would throw on every `sessions.json` written before this change and wipe every session on
the first launch after it. `nil` decodes as "no recorded project state", and restore falls back
to session-encounter order with every project expanded.

## Session status pipeline

Sidebar rows show what each session is doing. **This section describes the claude path**, which
is the one with the polled registry; codex reports its state over JSON-RPC and through
`CodexRolloutWatcher` instead, and both arrive as the same `SessionStatus` through the agent's
`AgentRuntime` (see "Agents" below). Two sources feed one map:

```
<account home>/sessions/<pid>.json ──> SessionStatusWatcher ──┐
  (Claude's own status registry,        (one per claude        │
   polled; see the design spec)          account, 500ms poll,  ├──> SessionStore.statuses
                                         keyed by sessionId)    │      [UUID: SessionStatus]
<transcript>.jsonl ────────────────────> TranscriptWatcher ────┘             │
  (outstanding Agent tool_use ids,        (one per session)                  v
   closed by <task-notification>)                                   SessionStatusIcon
                                                                     SessionNotifier
```

`<account home>` is `CLAUDE_CONFIG_DIR` for that session's account (`~/.claude` for the
built-in login) — resolved once per tab from the account the launching session runs as, not
a fixed constant. Before the 2026-08-19 accounts work every tab shared one app-wide watcher
rooted at `~/.claude/sessions`; now `SessionStore` keeps one `SessionStatusWatcher` per claude
account (`statusWatchers[account]`), built on first tab and stopped when that account's last
claude tab closes, so two logins' registries are never merged into one scan.

- **`ClaudeStatusFile`** — pure decode of one registry file. Fails closed: an unknown
  `status`, a torn read, or a pid/filename mismatch all yield nil, and the watcher keeps
  its last known value. The registry is undocumented and unversioned, so this is the
  compatibility boundary.
- **`SessionStatusWatcher`** — polls rather than watching vnodes because `claude` rewrites
  the file in place with no create/rename, so a directory watch would never fire. A crash leaks
  the file and macOS reuses its pid, so a file that predates the process now holding its pid is
  dropped. The listing, stats and decodes (`SessionStatusScanner`) run on the watcher's own
  serial queue, one scan at a time, and only the result comes back to main; a result older than
  one already reported, or landing after `stop()`, is dropped. Each beat the watcher holds the
  beat open (`WatchClock.holdBeat`), so the merged registry pass runs once per beat, when the
  last account's scan lands, or at the next beat for a scan still out (that account's last rows
  stand in). No pass runs until every account has been scanned once.
- **`TranscriptWatcher`'s sub-agent count** — since claude 2.1.276 every `Agent` runs in the
  background: its tool_result (`toolUseResult.isAsync`) only acknowledges the launch, and the
  agent ends at a later `<task-notification>` — read from the `queue-operation` enqueue, the
  `queued_command` attachment, or the delivered `user` record, whichever lands first, and matched
  by `<tool-use-id>` or by the launch's agent id as `<task-id>`. A `SendMessage` whose result
  carries `resumedAgentId` woke a stopped agent and counts it again, keyed by that call's id.
  Not cleared at turn end (the agents outlive it); only held ids are removed, so a notification
  for an unseen launch is a no-op. This fold alone starts at end of file on attach, so it misses
  agents launched before a Flight Deck relaunch; `subagentCount` is therefore
  `max(fold, SubagentWatcher's live depth-1 count)`.
- **`SubagentTree` and `SubagentWatcher`** — subagents are modelled children, not only a count.
  Every claude subagent at any depth writes `subagents/agent-<id>.jsonl` and `.meta.json` in its
  conversation's folder. `SubagentTree` (pure) builds nodes (`id`, `parentID`, `type`,
  `description`, `running` / `blocked` / `done`) from the meta file and the tail of the jsonl.
  A node is `done` when its last conversational record is assistant text with no `tool_use`.
  `blocked` comes only from attribution, never from the file alone. `SubagentID.isValid`
  (`^a[0-9a-f]{6,40}$`) guards any id joined onto a path. `SubagentWatcher` is one per
  conversation, owned by `ClaudeRuntime`. A steady tick stats the folder and the non-done files
  (`poll()`), and a full rescan runs when the folder's stamp changes or every 10s. Files older than the claude process start are ignored, and
  done agents stay until the session's next `UserPromptSubmit`. While the process start is
  unknown (before the first registry row pins the tab, and always after claude exits) the
  watcher reads no files and publishes nothing, keeping its last tree: "unknown" is not "all
  history", which would show an earlier run's half-finished agents as running. The store keeps a
  tab's tree across a lost registry row (the tree's lifetime is the runtime attachment, cleared
  at close, repin and retarget), because a blocked agent writes nothing and the watcher would
  never republish it. `applySubagents` stores every new tree but emits `activityChanged` only
  when the wire form changes; `modified` alone moves on every append to a live agent's file.
  On the Mac, `displaySubagentTree(for:)` marks the attributed node `blocked` (the rule
  `FleetProjection.wire` uses), and the count badge also shows while an agent is blocked.
- **Dialog attribution** — the plugin registers a record-only `PermissionRequest` hook
  (`Resources/ClaudePlugin/hooks/hooks.json`). It never decides anything and never changes
  `ComposerReadiness`. `DialogAttribution` matches the event to the preceding `PreToolUse` with
  the same `agent_id`, `tool_name` and canonical `tool_input`, because a subagent's
  `PermissionRequest` carries no `tool_use_id`. The result is `SessionStore.pendingDialogs`,
  cleared on `PostToolUse`, `UserPromptSubmit` and `SessionEnd`, and by `commitStatuses` on an
  observed end of the wait: the tab going from `waiting` to anything else (or losing its
  status), or a waiting tab's `waitingFor` changing. Never on "not waiting now":
  `PermissionRequest` lands ~70ms before the registry flips the tab to `waiting`. An end of wait
  seen within 5s of an answer (`answeredDialogGrace`) is the answered dialog's and retires nothing:
  claude reports it seconds late, when the next dialog is already up. Whatever the attribution
  says, Allow presses nothing while the screen shows a question
  (`AgentDialogDriver.showsQuestion`). Esc fires no hook, so
  `PromptService` also requires the call to be unresolved in the owning file. An attributed
  subagent call still unresolved in its own file is the open prompt (`openPromptAgent`). An
  unattributed open subagent call still refuses `subagent_prompt`. `answer(session:agent:…)`
  needs a valid id and a matching `pendingDialog`, else it refuses (`unknown_agent`,
  `prompt_changed`).
  **The attribution survives a relaunch of the app.** A release swap relaunches Flight Deck under
  claude processes that keep running, dialogs included, and `PermissionRequest` fires only once.
  So `HookEventWatcher` persists the pending set to `pending-dialogs.json` beside the log and, at
  launch, seeds `DialogAttribution` from it and replays the log's backlog (up to 1 MiB) through
  the attribution only. Readiness still starts at EOF. The file covers a dialog whose lines
  rotation has deleted, the backlog covers one raised or answered while the app was down, and
  replaying after the file lets a later `PostToolUse` clear it. `retireEndedDialogs` also drops
  the watcher's entry (`forgetDialog`), so a wait that ended is never restored. `PromptService`
  refuses an attribution into a subagent file last written before the tab's current claude
  process started: the dead process's call is unresolved forever, and no screen shows it.
- **Subagents on the wire** — `WireSession.subagents` (`[]` for claude, `nil` for codex and older
  Macs) and `openPromptAgent`, both carried by `activityChanged`. A claude tab with no status
  projects `[]`, never its stored tree, since no event could have carried it; the tree goes out
  with the `activityChanged` that brings the status back. `timeline.page` and
  `prompt.answer` take an optional `agent`; `TimelineService` then pages
  `subagents/agent-<id>.jsonl` with `sidechain: true`. All fields are optional, with no new event
  tag. The prompt is still never sent: the phone derives the card from the blocked agent's own
  `timeline.page(agent:)` with `OpenPrompt.find`, under "From <type> — <description>", and the
  answer carries the agent. The Mac re-derives from the same file before typing.
- **A session's activity is its tree's** — `SessionStatus.tree`: an agent reporting `idle` with a
  subagent still working shows `busy`, so the unread dot and "finished" notification wait for the
  last subagent. `waiting` is never lifted (it means the user must act). The agent's own report
  rides along as `agentActivity`, so `applySubagentCount` can re-derive the activity between
  registry ticks and commit a flip through `commitStatuses` like any other transition. `agentAsyncLaunchMarker` / `agentCompletionNotification` in the adapter-probe matrix pin
  both record shapes.
- **`SessionStore`** — merges registry activity with transcript-derived sub-agent counts and
  drops sessions Flight Deck does not own. Each tick computes the edges once, as
  `[StatusTransition]` (`old`/`new` status per tab), and hands that same list to its
  consumers, among them `applyReadState` (the sidebar's unread dot), `deliverNotifications`
  (`SessionNotificationPolicy`), `cancelSupersededPrompts` (drops a queued "Keep going"
  the moment a resumed session reports `busy` or `waiting` on its own), and `GuideGate` (guided
  tabs only, and not Flight Deck's own `/reload-plugins`). For a permission dialog of grok, agy or
  OpenCode the gate has three answers: refuse with a reason (`CommandPolicy`), approve a
  file inside the tab's own project folder or worktree or a public web page (`KnownTool`, then GuideKit's
  `AutoApproval`), or leave it to the person, as it does every shell command it does not refuse. `persist()` runs
  after all of them, so the on-disk snapshot's `activity` and `unread` fields reflect the same
  tick the sidebar just drew.
- **`SessionNotifier`** — behind the `Notifying` protocol, because
  `UNUserNotificationCenter.current()` traps outside a signed bundle and would take the
  unit-test bundle down.

Full field shapes, the decompiled status derivation, and accepted limitations are in
`docs/superpowers/specs/2026-08-11-session-status-indicators-design.md`. The persisted
`activity`/`unread` fields and the auto-resume prompt built on top of them are in
`docs/superpowers/plans/2026-08-15-auto-resume.md`.

## Composer readiness and the injection gate

Everything Flight Deck types into a live agent — a phone's prompt, `/rename`, `/login`, a
restore's "Keep going" — funnels through `SessionStore.inject` / `injectRename`, and both stand
behind one `injectionGate`. The gate used to be pure screen grammar: parse the viewport for the
composer's box-drawing characters and refuse anything else. That broke silently whenever an
agent changed its TUI. Since 2026-09-19 the durable half comes from each agent's own lifecycle
and the screen is consulted only to veto a dialog.

```
  claude                                          codex
  ──────                                          ─────
  Resources/ClaudePlugin  (bundled, loaded per    <rollout>.jsonl
    .claude-plugin/        session via              │
    hooks/hooks.json       --plugin-dir)            │  CodexRolloutWatcher
    scripts/record.sh                               │   (evidence of a live TUI)
        │ one JSON line per lifecycle event         │
        v                                           │
  ~/Library/Application Support/Flight Deck/        │
    hook-events-<debug|release>/events.ndjson       │
        │  HookEventWatcher (ONE for the app,       │
        │   shared WatchClock, tail-with-offset)    │
        v                                           v
        ╰──────────> AgentEvent.lifecycle(ComposerReadiness) ──> SessionStore
                                                                composerReadinessByTab
```

- **The plugin is data in the app bundle** (`Resources/ClaudePlugin`, a *folder reference* in
  `project.yml` — a plain group would flatten `.claude-plugin/` and `hooks/`).
  `ClaudePluginLocation.applying(to:bundle:)` appends it to whatever `--plugin-dir` flags the
  user already set, idempotently, so a resume does not accumulate duplicates.
- **`FLIGHT_DECK_EVENT_DIR` is what switches the feed on.** `record.sh`'s first line exits when
  it is unset, so a session launched without it reports nothing and stays `.unknown` for the
  life of the process. It reaches the pty through `AgentAdapter.launchEnvironment`, merged over
  `PreferencesStore.sessionEnvironment` by `SessionStore.launchEnvironment(for:adapter:orphaned:)`
  at both surface-config sites — *not* through `AgentAdapter.environment(for:)`, whose only
  production consumer is the Tools menu. Deliberately not keyed on having an account: a tab
  whose login was deleted launches with no account variable and must still report.
  `AccountLaunchTests` pins that the directory a tab is told to write to is the one
  `HookEventWatcher` tails.
- **Every hook command in `hooks.json` quotes `${CLAUDE_PLUGIN_ROOT}`**, because in production
  it expands to `/Applications/Flight Deck.app/…` and Claude Code runs hook commands through a
  shell.
- **`ComposerReadiness` is `.unknown` / `.live` / `.absent`, and nothing else.** Busy-vs-idle is
  absent because mid-turn injection is fine and activity already has an owner
  (`ClaudeStatusFile`). A dialog state is absent because denying a permission prompt with Esc
  fires no hook at all, so a `.dialog` would have no observable clear.
- **The gate**: `.live` → the viewport must be readable, and inject unless
  `AgentTextChannel.isKnownNonComposer` recognises a dialog on it; `.unknown` → the legacy
  `hasComposerBox` grammar, exactly what every tab did before this existed, which is the
  migration guarantee; `.absent` → refuse.
- **`hasComposerBox` cannot tell a composer from its corpse, so `.absent` is the only thing
  that refuses a dead agent.** Claude Code does not clear the terminal on exit: the box it drew
  is still the last one in the viewport with the process gone, and a live pty probe
  (2026-09-21) had `hasComposerBox` answering `true` after the exit exactly as it had before
  it, with no dialog for the veto to catch. So `.unknown` is a fallback for a tab nothing has
  *reported* on, never a way to refuse one known to be dead.
- **The dialog veto recognises a dialog, never a composer**, and so fails *open* on an
  unfamiliar screen. Per agent it is the footer token (`Esc to cancel`, plus codex's
  `esc to go back`) **or** a marker line (`❯` / `›`) followed by numbered ` N. ` rows.
- **`.live` is not sticky, and the demotion is graded by how certain the death is.** Neither
  agent reliably announces its own death — `SessionReaper` escalates to SIGKILL, so
  `SessionEnd` usually never fires, and codex has no session-end record at all. On any tick
  where no registry row names a claude tab's conversation, `applyRegistry` demotes it: to
  **`.absent`** when the tab had an anchor and a `kill(pid, 0)` says that pid is gone (a
  certain death, refused without consulting the screen), and to **`.unknown`** otherwise — a
  tab that was never anchored is indistinguishable from one in the boot window, and the
  multi-account merge makes every tab of a not-yet-scanned account look unanchored while its
  agent is perfectly alive. The demotion never promotes, so `.absent` survives later ticks; it
  clears the hook watcher's per-session memory, so a resumed claude's `SessionStart` is
  reported as news rather than swallowed as unchanged; and a registry row appearing where there
  was none frees an `.absent` tab back to `.unknown`, which is what recovers a tab with no hook
  feed at all. Between ticks, `injectableReadiness` re-probes the anchor's pid at the instant
  of injection and answers `.absent` on the same evidence, which is what covers `submitPrompt`
  and `rename` — the two callers that inject inline rather than from the tick.

Design record: `docs/superpowers/specs/2026-09-19-hook-fed-composer-state-design.md` and
`docs/superpowers/plans/2026-09-19-hook-fed-composer-state.md`. Several of their decisions were
overruled during execution; each such site carries a superseded note naming the ruling that
replaced it and what shipped instead, so the two are safe to read — but **this section is the
authority**, because the ledger those notes cite
(`.superpowers/sdd/2026-09-19-hook-fed-composer-state/progress.md`) is git-ignored and exists
only on the machine the work was done on.
## Agents

`Sources/FlightDeck/Agents/` is the per-agent adapter protocol referenced from "Session
status pipeline" above — `AgentAdapter`, implemented by `ClaudeAdapter`, `CodexAdapter`,
`GrokAdapter`, `GeminiAdapter` (`Agents/Gemini/`, driving the Antigravity CLI `agy`) and
`OpenCodeAdapter` (`Agents/OpenCode/`), dispatched through the `AgentID` switch rather
than held as an existentially typed value. Each supplies its own runtime, dialog driver, turn
recovery and timeline mapper.

**One agent identity.** `AgentID` (`claude`, `codex`, `grok`, `gemini`, `opencode`) lives in IntakeKit,
because the planning runner links IntakeKit alone; it replaced the app's old `AgentID`,
IntakeKit's `Harness`/`ModelFamily` and Level 3's string `HarnessID`. Raw values are the
storage format, and files keep the JSON key `harness` wherever they used it. Each adapter's
`static var profile` is the agent's headless facet — the same `AgentProfile` the runner gets
from `AgentProfiles.profile(for:)`. `AgentID.tabReady` gates every surface that opens a tab
(the agent list behind the New Session menus and ⌘N, a project's default-agent picker,
`RoutingCapabilityRegistry.standard()`, `SwarmSpawner`); every agent is tab-ready now that
grok and gemini have real adapters, and the gate stays so a future agent can exist headless
first (`AgentID.$tabReadyOverride` is the test seam that keeps the gate exercised). The
headless types are `HeadlessRequest`, `HeadlessCommand`,
`HeadlessOutput`, `HeadlessSession` (`Sources/IntakeKit/Headless.swift`).

**grok** (`Agents/Grok/`) runs `grok -s <tab id>` and resumes with `grok -r <id> || grok -s
<id>`. Its session lives in `$GROK_HOME/sessions/<percent-encoded cwd>/<id>/`: the transcript
is `updates.jsonl` (ACP `session/update` records, `GrokTimelineMapper`), status comes from
`events.jsonl` plus the `active_sessions.json` process registry (`GrokRuntime`, folded by
`GrokStatusFold`; no hook is installed), and the title from `summary.json`. Its composer is a
rounded box with no placeholder; a draft is set aside with grok's own Ctrl+S stash
(`GrokTextChannel`). Its cards are answered by the row's own key and never by Return
(`GrokDialogDriver`, `AgentKeyedDialogDriver`), because the first card of a session focuses
"always-approve"; a permission deny and interrupt are Ctrl+C (`AgentAdapter.interruptKey`). A
question's deny is Shift+x instead, grok's "dismiss, the agent continues", where Ctrl+C would
cancel the turn (`AgentQuestionDismisser`, `SessionStore.performDismiss`): read-guarded like an
answer — Tab first when the card's keyboard is parked, never into an open editor, and a card still
up after the press is filed as `keyed-screen-mismatch`, never pressed again. A question —
one or a set, single-select, checkbox or typed — is answered by `GrokAnswerPlan` through
`AgentKeyedQuestionDriver` and `SessionStore.performKeyed`: each step re-reads the card and
must find the right question (`[i/n]`), its labels and its checkboxes before any key goes out,
because a grok digit commits (it advances, and submits on the last question). Extra boxes are
ticked with Space after clamping the colour-only cursor with `↑`; a typed answer is `z`, a
paste and the one Return the drive ever sends, into the open editor. grok writes
`multi_select`, which `GrokTimelineMapper` renames for the phone. A subagent's permission card
is drawn in the parent's TUI but recorded only in the child's own session
(`<parent>/subagents/<id>/meta.json` names it; `GrokSubagents`): the runtime counts running
children's unresolved requests into `waiting`, and the reader offers the child's call, attributed
to the child (`AgentOpenPromptReader.owningSubagent`, `vouchedSubagentPrompt`,
`subagentTranscript(for:agent:)`) so the phone reads the child's file and the answer needs no
hook log. Usage is the weekly figure from the billing line in `$GROK_HOME/logs/unified.jsonl`
(`GrokBillingSource`). The evidence is `.superpowers/grok-tui-facts.md` and
`grok-tui-facts-2.md` (grok 1.0.30).

**OpenCode is the server-shaped agent** (`Agents/OpenCode/`, probed on opencode 1.18.34). One
`opencode serve` per account (`OpenCodeServer`, spawned detached and re-adopted across Flight Deck
restarts, password-protected, port kept stable so attached TUIs reconnect by themselves); every
tab is `opencode attach <url> --dir <cwd> -s <ses_id>` against it, which is also the process a
tab's lease follows (argv[0] `opencode`). An account's home is an XDG data root bound by
`XDG_DATA_HOME` (`~/.local/share`, a sibling such as `~/.local/share-work`): OpenCode has no
narrower variable for its database and provider logins. Almost every capability is a request to
the server rather than keystrokes: a phone message is `prompt_async` (per session, queued behind
a running turn, never touches the composer), a rename is `PATCH /session`, and a permission or
question is answered by its request id through `AgentAdapter.promptResponder`, which
`SessionStore.answerPrompt`/`abortPrompt` consult before any keystroke driver. Channels learn
which tab they act for from `TargetedInjector`, the addressed `TextInjecting` the injection gate
hands every channel. Identity is negotiated and **derived**: OpenCode mints `ses_…` ids and
accepts none, so the store's `UUID` is a name-based UUID of it (`OpenCodeIdentity`). History
lives in SQLite, so `OpenCodeMirror` keeps one append-only JSONL file per session — settled
messages plus `prompt.asked`/`prompt.resolved` records for requests OpenCode never persists, and a
`prompt.call` record for the call each permission is for (its tool and `workdir`, which the request omits) —
and the timeline pager, ⌘K, the prompt reader (`transcriptCarriesOpenPrompt` is true), Flight
Control's `AgentOutputScan` and the hand-off transcript pointer read that file like any other
transcript. A subagent is a child session; `OpenCodeRuntime` folds children onto the root tab.
OpenCode reports no quota, so it has no usage meter (`OpenCodeRoutingCapabilities`).

Headless planning runs `opencode run --format json` (`OpenCodeProfile`, `HeadlessCommand
.openCodeArguments`). It has no schema flag, so the schema rides in the prompt and `SchemaRepair`
gets its one resumed retry (`-s <id>`). A seat is one of two OpenCode agents defined in
`OPENCODE_CONFIG_CONTENT` — read-only (`read`/`grep`/`glob`/`list`, every other tool `deny`, which
removes it from the model's list) or the integrator (those plus `edit` under its work dir, by a
pattern relative to the git worktree holding it, the form OpenCode matches) — with
`OPENCODE_DISABLE_PROJECT_CONFIG` set, because a project `opencode.json` beat
`OPENCODE_PERMISSION` when probed. `OpenCodeLiveTests` runs both the tab adapter and these seats
against a real `opencode` with a scripted model (`scripts/test-opencode-live.sh`).

**A new `AgentID` must not break an older build's files.** `sessions.json` and `preferences.v1`
are written with every entry naming an agent outside `AgentID.readableByEveryBuild` (claude and
codex — what a pre-unify build can decode) moved to side keys older builds ignore, and merged
back on load (`AgentForwardCompatibility`); the side keys decode element by element, so a later
build's unknown agent costs that entry and never the file. `AccountList.legacyAccounts`/`legacyPools`
filter the flat mirrors by the same set. An older build that SAVES drops the side keys.

**Accounts and pools are one list.** `AccountList` (`Agents/AccountList.swift`, stored as
`Preferences.storedAccountList`) holds accounts and single-agent pools, one level deep, each
account at most once. `PreferencesStore.effectivePools` derives Level 3's pools from it: a
synthesized `<agent>-default` of the agent's unpooled live accounts, then each pool entry.
`storedAccounts` and `capacity.pools` are written as a mirror (claude and codex only) so an
older build installed over this one keeps the same account ids. A project assigns each agent
an `AccountAssignment` — `.account(UUID)` or `.pool(PoolID)` — stored under `accounts` and
`accountPools` respectively, so the old key keeps its old shape. Settings → Accounts
(`AccountsSettingsTab`, rules in `AccountsPaneModel`) is the only editor of the list.
Each agent may also have an explicit **default** — an account or a hosted user pool, chosen by
Make Default there — stored as `Preferences.storedAgentAccountDefaults` (`AgentAccountDefaults`,
`{accounts: {agent: uuid}, pools: {agent: poolID}}`, a key an older build ignores; absent means the
topmost live account, so nobody sees a change until they choose). It applies to every project
with no assignment for that agent: `PreferencesStore.effectiveAssignment(for:project:)` is the
project's assignment, else its nearest ancestor folder's (below), else `effectiveAccountDefault`
(the default, if it still names a live account or a pool with a live member, else nothing). A default is cleared with the thing it names
(`markAccountRemoved`, `removePool`); moving an account between pools leaves it the default, being
the same account.
Assignments **cascade down folders**: a path with no assignment for an agent takes the one on its
nearest ancestor that sets it (`PreferencesStore.inheritedAssignment(for:project:)`, which also
returns the source folder), before the agent default applies. Ancestry is path-component-wise on
standardized paths, so `/a/foo` is not above `/a/foobar`, and a worktree under a project inherits
that project's. A folder is just another `projectSettings` record, keyed by its path, so the
removal paths above clear it too. Only `accounts` cascades; `defaultAgent`, options, flywheel and
the drawer stay per-path. Settings → Projects lists open projects plus every path with a record,
and "Add Folder…" adds a folder that is not an open project so it can carry settings (listed with
a folder icon; one with no settings drops out once deselected). In a path's account picker the
unset row reads "Inherit from <folder> (<account or pool>)" when an ancestor sets that agent, else
"Default (…)".

**An account is pinned to the login it was registered as, and the folder is held to it** (account
mismatch guard, 2026-11-13). Identity used to be a label that followed the folder, so a `/login` as
somebody else inside "Work"'s folder rewrote the label and "Work" went on running as another person
with its projects, pools and usage following. Now `AgentAccount.pinnedIdentity` is the promise and
`cachedIdentity` the label; `PreferencesStore.refreshAccountIdentities(only:)` reads each home and
hands the answer to `AccountPinPolicy.apply` (`Agents/AccountPin.swift`, pure): the same email (case
and padding ignored) refreshes the label; a different one is RECORDED as `observedIdentity` — which
alone makes the account `isMismatched` — and the label stays on the pinned login; **signed out (no
email, or no reader: gemini, opencode) is never a mismatch**. An account with no pin takes its first
read as its pin; `Preferences.migrateAccountPinsIfNeeded` pins every existing account to its cached
identity at load (a new optional field, so older blobs decode and older builds ignore it), `addAccount`
pins an account added already signed in, and `relocateAccount` re-pins to the new folder. The read
runs on the Accounts pane's timer, at the start of `SessionStore.launchAccount` and `resumeTarget`'s
owner check (before any resolution, so a folder fixed outside Flight Deck launches at once),
in `restore` and `resumeExisting`, and when a tab's turn ends or its agent exits
(`reconcileAccountsOfFinishedTurns`, off the status tick's transitions). All of them go through
`SessionStore.reconcileAccountIdentities` (`SessionStore+AccountGuard.swift`), which posts ONE
notification per mismatch occurrence (the policy's `startedMismatch`: the account was not mismatched,
or the observed login changed; an unchanged mismatch ticking on says nothing), keyed by the account.
Only the pane's timer and its Refresh Identity item blank the label when a folder is signed out
(`relabel: true`); the launch, resume and turn-end reads look for the guard alone, because a launch
that blanked the label of every account whose file was briefly unreadable broke `/switch-account`'s
by-email matching (found by the full suite).
**What a mismatch does:** `AccountList.effectivePools` leaves the account out of every pool, which is
the one place pools skip it (leases, thaw, `/switch-account`'s pool pick, usage attribution);
`AccountResolver.resolve` fails an assignment to it, or an unassigned project whose topmost account it
is, with `.accountMismatched` (never the next account: that is the wrong-login bug); `launchAccount`
refuses a named account the same way. `SessionStore.reportLaunchFailure` turns that refusal into
`accountGuardRequest`, the sheet `RootView` presents (`AccountGuardSheet`), instead of the OK alert;
`restore` and `resumeExisting` rebuild a tab on it without typing a resume (one sheet per restore, not
per tab, and not for a tab whose agent is still alive in its daemon), and `loginMismatchedSessionIDs`
puts the warning badge on every tab running on it — the existing account badge in its orange form,
whose popover is the same `AccountGuardContent`. **Running tabs are never interrupted.**
**Fixes** (`AccountGuardAction`): *Accept* re-pins to the observed login, with an optional rename;
*Sign back in* opens the usual sign-in tab in the account's home (`claude auth login --email <pin>`
for claude; `codex login` and `grok login` have no address option, so the sheet says which address to
choose) and polls the folder until it reads right; *Use another account* opens the existing
`AccountPickerSheet` for the tab (for a refused launch, a menu of the agent's other accounts starts
the tab there); *Restore previous login* and *Keep as a new account* use the saved login below.
**The saved login** (`Agents/AccountCredentials.swift`, `AccountCredentialIO.swift`): per-agent
`AccountCredentialLocator` says where a login lives — claude: the login-keychain item `Claude Code-
credentials-<first 8 hex of sha256(config dir path)>` (account = the user name; verified against the
claude binary's own `security add-generic-password -U -a … -s … -X …` and six real homes), the
`oauthAccount` key of `<home>/.claude.json`, and `.credentials.json` when present; codex and grok:
`<home>/auth.json` (codex only while `cli_auth_credentials_store` is not `keyring`); gemini and
opencode: **unsupported, with a stated reason** (gemini's single `gemini`/`antigravity` keychain item is
shared by every install; neither has a per-account home or an identity reader, and the Accounts pane
footer says Flight Deck will not warn about them). `AccountCredentialVault` keeps one copy per
account in Flight Deck's OWN keychain items (service `dev.flightdeck.account-login`, account = the
account id, the `HostSecretStoring` shape; never a plain file): `snapshotIfChanged` runs only for a
login that just read as its pin, re-checks the identity after reading the bytes, and writes only when
the bytes differ — so a token refresh or rotation re-snapshots, and a mismatched login never replaces
the good copy. Every keychain and file touch is behind `AccountCredentialIO` (tests use fakes and
temporary directories; `SessionStore.accountVault` is nil unless `FlightDeckApp` installs the real
one). The real keychain half shells to `/usr/bin/security` rather than calling `SecItem*`, because
claude's items trust `security` and not Flight Deck, so `SecItem*` would prompt, and a write goes down
`security -i`'s stdin, not argv. Restore writes the copy back, verifies the folder reads as the pin,
and reports `restoredButDead` when the saved bytes are known unusable (what the bytes can say: no
refresh token); a refresh token the provider rotated away looks fine locally and shows only when the
agent next runs, which is why "Sign back in" stays one click away. Keep-as-new copies the CURRENT
login into a sibling folder (`<home>-<email local part>`, the prefix `AccountDirectory.discover`
finds), verifies it reads as that login there, then restores the old one; credentials and the
`oauthAccount` key only, never conversations or transcripts.

**One resolver turns an assignment into a login.** `AccountResolver` (`Agents/AccountResolver.swift`,
`SessionStore.accountResolver`, built on `UsageService.shared.ledger`) answers which account a
project's work for one agent runs as. No assignment → the agent's default if one is set (an account
as below, a pool leased exactly as if the project named it — tabs, planning seats, thaw/rollover,
`reacquire`, `/switch-account`'s `isAssigned` and the index's unset choice all read the same
`effectiveAssignment`), else the agent's first live account; an account →
that account (a tombstone is missing, never another login); a pool → a `CapacityLedger` lease on the
first member under soft (`LeasePolicy`). When the ledger leases nothing the work still starts on a
pool member: the first member if the ledger has not seen the pool yet, the first over-soft member,
or — every member over hard — the one with the most headroom plus a notice to show. Tabs lease in
`SessionStore.launchAccount`, hold the lease under the tab id once filed (`fileLease`, which posts
the notice), and release it in `closeSession`; every creation path that fails after the lease gives
it back. **The lease follows the agent process, not the tab** (round 2): `SessionStore
.reconcileTabLeases`, every 5 s from `maintenanceTick`, asks `AgentProcessProbe` whether a process
started as the agent's binary (argv[0] = the profile's `binaryName`; `p_comm` is a versioned file
name for claude and grok) runs under the tab's fd-abduco daemon or surface. Gone for 30 s → the
lease is released; running with none → `AccountResolver.reacquire` adopts a lease on the account the
tab is stamped with, never a fresh pick, and only when the project's pool lists it. That is also how
tabs restored after a relaunch lease again. **Smart sleep moves the lease** (round 2,
sleep-lease-rollover; this replaced "a SIGSTOP'd agent keeps its lease"): the sleep controller's
freeze hook (`SessionStore.agentFroze`) releases the tab's lease at once and records its composer
draft (`AgentTextChannel.draft`) while the surface still exists, and the sweep never re-leases a
tab the controller holds. The thaw (`wakeIfAsleep`) asks `AccountResolver.thawPlan`: an account
that is not spent (not over its pool's hard threshold, not refused) wakes in place and re-leases
THE SAME account through `reacquire`, even past soft or the pool's cap. A spent one, when the
agent froze idle at a readable composer, the agent has an `AgentID.conversationTransfer` and
hand-offs need no confirmation, rolls over (`SessionStore.rollOver`): the pool leases another
member, the conversation is moved into that account's home (claude `projects/<cwd>/<id>.jsonl`
plus its `<id>/` sidecar; codex the dated rollout plus its `session_index.jsonl` line, with the
tab's `transcriptPath` repointed; grok the `sessions/<cwd>/<id>/` directory; OpenCode `opencode
export` from the old data root and `import` into the new, run in the tab's directory). The move
has two halves (`AgentConversationTransfer`): a copy is staged while the old agent still runs, the
frozen process is killed, and `retireSource` then moves the source over the staged copy (carrying
anything written after the copy; OpenCode runs `opencode session delete` in the old root), so one
copy remains. The move is logged in the search index (`SearchIndex.recordMove`, reason
`rollover` or `switch-account`). Then the tab is restamped and the same conversation id is resumed
under the new home,
and the draft is pasted (never submitted) once the new composer is up. Any blocker — frozen in a
dialog, unreadable composer, gemini (single account), confirm on — or no other member with
headroom thaws in place on the spent account with a notice; a swarm agent's account is left to the
hand-off driver.

**A moved claude conversation is launched with claude's account dialog off.** Every claude
transcript carries a `session-owner` record naming the login that started it, and from 2.1.339
claude stops a terminal resume under another login on "This session belongs to another account".
Its only way on is a copy: a new conversation id, named "<name> (Branch)".
`SessionStore.launchEnvironment` reads that record at every claude launch (`ClaudeSessionOwner`)
and, when the owner is another claude login registered in Flight Deck, sets claude's own switch,
`CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`, for that tab. The conversation then resumes under its own
id and name. It is decided from the transcript, not passed along by the move, because claude never
rewrites the owner: a relaunch, wake or reopen would meet the dialog again. An owner that is none
of the user's logins leaves the dialog on. Flight Deck never edits the record. If claude makes
such a copy anyway, `repin` follows the new id and keeps the tab's name.

**`/switch-account` is the same move on demand.** `rollOver` takes an origin: `.thaw` retires a
frozen agent (`sleepController.forget`), `.requested` retires a LIVE one (surface torn down,
`daemonControl.terminate`) and words its notification as "you asked", not "over its limit". The
trigger is `SessionStore.requestAccountSwitch`, reached from the local control socket (below). It
refuses, in one line and without killing anything: an unknown tab, an agent with no
`conversationTransfer` (gemini), a swarm agent, a tab the sleep controller holds ("open it, then
try again" — a tab that is asking cannot be asleep, so waking it first would only be reachable
from another shell), and a move already in progress (`rollingOver`). It never refuses a busy tab
(2026-10-15): the typed `/switch-account <target>` always arrived mid-turn — the command's own run
is the turn — and a background subagent lifts an idle tab's `activity` to busy, so the old idle
gate refused both. The answer goes back first; the move starts `accountSwitchDelay` (0.8 s) later,
because the claude that asked is the process it kills. `windDown` then waits up to
`accountSwitchGrace` (3 s) for the agent to settle by itself — `agentActivity`, never the lifted
`activity`, idle or `answerless` waiting — and otherwise sends the agent's interrupt key every 5 s
until it settles or `accountSwitchWindDownLimit` (30 s) passes, after which the move goes ahead
anyway. It reads the composer (`textChannel.draft`) before the first key and after; an unreadable
composer no longer cancels the move, it moves with a notice that unsent text stayed behind. The
draft comes back through `pendingDrafts`. A turn that starts while the conversation is being
copied is wound down and the copy redone (up to `accountSwitchCopyAttempts`). When the move cut
anything short — a turn it interrupted, or background subagents and shells, which die with the
process — `rollOver` queues `accountSwitchContinuePrompt` in `pendingPrompts`, typed once the
resumed composer is up (the draft waits for it, so the two are never submitted together) and
dropped if the resumed agent picks its turn back up itself (`cancelSupersededPrompts`). A tab whose
last turn died on an API error (`apiErrors`, read at the request and again after the wind-down) is
idle with nothing to cut short, yet a spent or refused account is the usual reason to switch, so it
gets `accountSwitchRetryPrompt` the same way (2026-12-21). A tab whose last turn finished is not
typed into. The old lease is released with the old
process and the new account is leased by `reacquire` only when the project's assigned hosted pool
lists it. Naming is `AccountResolver.switchDecision` (`Agents/AccountSwitch.swift`): a target is an
account's email, name or id, or a pool's label or id (exact, case-insensitive), among the tab's
own agent's live accounts only; a name two things share is refused with both listed. A pool
resolves to the first member in pool order that is **below its limit** (`isBelowLimit`: ledger
state `underSoft` or `unknown`, so an idle account with no reading is usable, and never
`overSoft`), skipping the tab's own account; none left refuses naming the pool. That is
`LeasePolicy`'s notion but not `resolvePool(leasing: true)`, which would pick over the current
account too and prefer an under-soft member to an earlier unknown one. An explicit account that
is over its hard limit is moved to anyway and the answer says so; the tab's own account answers
"Already on …".

Planning runs use the same resolver through its `AccountResolving`
conformance (`Intake/PlanningAccounts.swift`), but keep their own lease book (the runner
controller's `heldAccounts` plus `accounts.json`, which survives a relaunch) rather than
`hold(for:)`, so one lease is never in two books.

**Adapter capabilities are optional statics, `nil` is the refusal.** `textChannel` (how a
message is typed into the agent's live terminal), `dialogDriver` (how a select-list dialog
the agent raised is driven) and `turnRecovery` (how a turn lost to an API failure is
revived) are all declared the same way on `AgentAdapter`: a static property an agent either
answers or leaves `nil`, dispatched through the `AgentID` switch rather than asked of an
instance. A `nil` is not a missing feature to fill in later — it **is** the refusal, so an
agent that cannot support a capability is refused it at one site instead of scattering a
predicate that could disagree with the implementation. `turnRecovery` additionally decides,
per agent, which of its own error vocabulary is worth retrying — see "API-error auto-retry"
in [FOLLOWUPS.md](FOLLOWUPS.md) for the codex allowlist and its fail-closed default.

**Gemini learns its identity after launch.** agy cannot be told a conversation id: it mints
one on the first submit (and on `/clear`), and answers `--conversation=<unknown>` by silently
minting a fresh one. So a gemini tab is born pinned to its own id, `resumeCommand` resumes only
an id that has a step store (`conversations/<id>.db`), and `GeminiRuntime` re-pins the tab
(`AgentEvent.rebound`) to whichever `presence/<id>.lock` a process in the tab's own tree
(its fd-abduco daemon or its surface's shell) holds open — per-tab, so concurrent launches
cannot cross. Status comes from agy's own files, read-only, with nothing installed into agy:
busy/idle from `conversation_summaries.status`, waiting from a WAITING row in the step store
(which `GeminiOpenPromptReader` also reads — agy never writes a waiting step to its JSONL), the
title from `annotations/<id>.pbtxt`. Quota is `agy -p /usage --output-format json` (no tokens),
run only after `agy models` confirms agy is signed in. Deny on an agy dialog is its last row,
never Escape, which cancels the whole turn.

**A gemini dialog reaches the phone in words.** Every other agent's phone card is derived on
the phone from its own copy of the transcript, and only the call id travels
(`WireSession.openPromptCall`). That cannot work for agy, whose waiting call is never a
transcript record. So `AgentOpenPromptReader.transcriptCarriesOpenPrompt` (no default; claude
and grok `true`, gemini `false`) decides two things. First, for a `false` reader the Mac sends
its own derivation as `WireSession.openPrompt` (`WireOpenPrompt`: call id, kind, tool, summary
or questions), on the same `activityChanged` as the call id, so a supersede moves both in one
fold and a closed dialog clears both. The phone uses it only when its own `OpenPrompt.find`
finds nothing, and only while `waiting` and while `openPromptCall` names the same call. The
answer goes back through the normal `prompt.answer` path, `PromptService` re-derives from the
step store before a key moves, and the gemini driver denies on the last row, never with Esc.
Second, `PromptService` neither caches a `false` reader's answer on the transcript's stamp
(a new dialog does not move the transcript) nor widens its tail read (no window can hold the
record). `GeminiRuntime` reports `waiting` again when the waiting call changes while the tab
stays `waiting`, so a fleet with no claude tab, and therefore no registry tick, still re-derives
on a supersede. The field is absent for every other agent, so an older phone sees the bytes it
always saw. A `kind` this build cannot draw decodes to no card, and a malformed value drops the
card, not the snapshot (`try?`).

**A claude dialog that exists only on the screen reaches the phone the same way.** claude's own
TUI menus (`/login`, `/model`, a resume picker) are never written to its transcript, so
`OpenPrompt.find` names nothing for them. Past the same 5 s debounce `answerless` rides (the
unnameable episode in `SessionStore.derivedOpenPromptCalls`, so the ordinary status/transcript
race never reaches the screen) the Mac reads the live viewport and asks
`ScreenPromptReader` — `ChoiceDialog.menu` for a numbered single-select list, plus the OAuth
sign-in's paste-code screen. What it finds goes out as `openPromptCall` + `WireSession.openPrompt`
under a call id that names the *screen* (`ScreenPromptID`: `screen:<fnv1a64 of the question and
labels>`, `signin:<fnv1a64 of the OAuth state>`), so a different menu is a wire change and a cursor
move is not. A menu is an ordinary `"question"` offer, which a phone built before this already
draws; the sign-in is a new `"signin"` kind carrying the authorize URL (`ClaudeSignInURL` vets it
on both ends: https, `claude.com`, a non-loopback `redirect_uri`, a `state`). The phone prefers an
offer that is the very call the Mac says is open when its id is a screen id, because the
transcript is what could not name it. `prompt.answer` for a screen id is routed by `PromptService`
to `SessionStore.answerScreenPrompt`, which re-reads the screen instead of a transcript: refuse
`prompt_changed` unless the screen still reads as the dialog the id names, check the row's label,
move the cursor, confirm it landed and the identity held, then Return. A sign-in's code is the
wire's existing free-text `AnswerSelection`, pasted with `sendText` and followed by Return only if
the sign-in is still on screen. Claude only; an unnumbered menu (the first-run theme picker) makes
no card by design, with one framed exception. 2.1.346 draws some dialogs (`/chrome`) as a
**panel**: a full-width rule above and below (the bottom one is the composer's border, with the
session name in its right end), a title, prose and status lines, one unnumbered `❯` list, and a
key hint with an `enter to select` segment (`↑/↓ to navigate · enter to select · esc to close`). `ScreenPromptReader.panel` reads it after `menu` and
refuses numbered rows, so no menu card changes. The frame stands in for the missing numbers. It
needs the hint with a rule under it, exactly one cursor inside, and a run of rows at the cursor
row's text column, with a blank or less-indented line on each side. When a heading ending in `:`
sits above the rows, it is the card's question and the panel title is its header; otherwise the
title is the question. A row's text after a run of two or
more spaces is its detail (`Browser 1` / `macOS`). `answerScreenPrompt` drives it like the trust
screen: the panel's own cursor and labels, checked before the arrows and again before the Return;
a deny is one Escape (`chrome-panel-menu-346.captured.txt`, `chrome-panel-346.captured.txt`).
`ClaudeTextChannel.isKnownNonComposer` vetoes typing into it by the same reading. See `docs/HANDOFF-phone-answering.md`,
"Dialogs that exist only on the screen".

**claude's folder-trust screen is the one exception to both rules above, because it comes before
everything.** claude shows it in a folder its account has never trusted, before it writes a status
file or fires a hook, so the tab has no registry row and no activity at all: nothing is `waiting`
for the screen read to be asked of, and the tab used to look dead. `SessionStore.applyRegistry`
therefore asks the screen of a claude tab that has no row (`trustScreen(for:)`, never waking a
sleeping surface), and a trust screen makes it `waiting` / `"folder trust"`, offered at once with
no debounce since there is no transcript to race. The screen has its own reader,
`ScreenPromptReader.workspaceTrust`, because since 2.1.310 its rows are unnumbered (`❯ No, exit`
first and focused, `Yes, I trust this folder` under it), which `ChoiceDialog` refuses by design; in
place of numbers it requires the `Accessing workspace:` header, exactly the two labels on adjacent
lines, one cursor, and no `❯` below them. In a linked worktree the yes reads `Yes, I trust this folder
and its repository`, and the reader also takes the repository it names. `answerScreenPrompt` drives it with that reader's cursor
and labels, re-reading before the Return like every other screen answer.

**Folder trust is carried between claude accounts by answering, never by writing config.** When
another claude account's `.claude.json` trusts **exactly** that folder — a trusted parent does not
count — the Mac answers "Yes, I trust this folder" itself (`answerTrustScreensTrustedElsewhere`,
`ClaudeFolderTrust`), and claude records the trust under the new account as a click would. Writing
`projects[<folder>].hasTrustDialogAccepted` directly was rejected: every running `claude` on an
account holds its config in memory and rewrites it whole, so an outside write races them. The
answer waits `trustScreenSettle` (1.5 s) after the screen appears — against a real 2.1.310 a Return
sent the instant the rows were drawn was dropped — and is tried up to three times, 3 s apart, each
from the cursor it reads then and each ending on the same read-back before any Return. More than
once because once failed live: a tab reattached at relaunch had not repainted its arrow by the
re-read, so the Return was refused and the screen sat there. The longer yes of a worktree trusts a whole
repository, so it is answered only for a lane's own worktree ("Lanes and landing"), when that repository is
the tab's project and an account trusts the project. In any other tab a person answers it.

## Tab navigation

⌘⇧[ / ⌘⇧] move the selection along `sidebarRows` — exactly what the sidebar draws, top to
bottom, wrapping at both ends. A project row is a stop of its own (selecting it opens that
project's view), and a collapsed project's sessions are skipped rather than selected invisibly.
If the selected session is hidden inside a collapsed project, that project's header row stands
in for the current position, so cycling still moves one row from where the user actually is
instead of jumping to an end. `SessionStore.selectNextSession()` / `selectPreviousSession()` are
the entry points; the wraparound algorithm lives in the private `cycleSelection(forward:)`.
`TabNavigationCommands` supplies the Window-menu items.

A project's own view counts as a place the user was: `selectProject` records a
`.project(path:)` history entry from `displayedTarget`, the project's standardized path, so
Back and Forward reopen it — by that path, so it survives a relaunch — the same way they reopen
a session.

The menu items are the *mechanism*, not decoration. AppKit gives the Ghostty surface's
`performKeyEquivalent` first refusal, and libghostty binds both shortcuts by default — but as
`consumed`-only bindings, which `MenuKeyEquivalents` routes to the main menu first. Before this
feature the keys were claimed by the surface and the resulting `previous_tab`/`next_tab` action
went nowhere.

Back (⌃⌘←) and Forward (⌃⌘→) navigate a persisted selection history of up to 50 entries per stack, recalled by `SessionStore.goBack()` / `goForward()` and never landing on the row already showing. The history persists across relaunches in `SessionSnapshot` and is populated by every visible selection change — a manual click, a new session selecting itself, the sibling `closeSession` falls back to, and ⌘⇧[ / ⌘⇧] cycling included. Only `restore()` and Back/Forward's own traversal are silent: replaying where you already were, or where the app already had you, is not a new place to record.

⌘/ (Help ▸ Keyboard Shortcuts) opens a filterable overlay listing every one of these chords
plus the rest of the main menu's, derived from the live menu bar rather than a hand-kept list
so it never drifts. `ShortcutCatalog` walks `NSApp.mainMenu` into groups keyed by top-level
menu (`ShortcutCatalog+AppKit.swift` does the `NSMenuItem` adaptation; the catalog itself is
pure so it tests without AppKit's menu machinery); `ShortcutOverlay` renders and filters them
as a dark glass command sheet — one keycap per key (`ShortcutCatalog.keycaps`), groups split
into two height-balanced columns in menu order (`twoColumns`), ↑↓ moving a highlight through a
local key monitor because the focused filter field's editor eats arrow keys first.
Chords the terminal alone handles (⌘←/⌘→ line start/end, ⌘K clear) are not in the menu, so
they are correctly absent from the overlay too.

The overlay lists Flight Deck's own chords, not every Mac app's: `ShortcutCatalog.isStandard`
drops the standard items (Undo, Copy, Paste, Hide, Quit, Minimize, Emoji & Symbols, Help…) by
selector, and Settings by its reserved ⌘,, and ⌥-alternates are dropped too. They filled a third
of the overlay (shortcut audit, 2026-12-14). The same audit took the chords off the Run menu
(eight planning chords listed whether or not a plan was on screen) and replaced SwiftUI's File ▸
Close group, whose ⌥⌘W Close All quit the app by closing its only window, with a chordless
Close.

Chords bound on controls rather than menus (⌥⌘I inspector, ⌥⌘S intakes, ⌃⌘A archive plan, the task
views' ⌘1–3, ⌘↩ on Triage or Release) lead the overlay in an "On Screen" group while their control is
visible. They are not menu items because a menu's key equivalent is offered ahead of Ghostty's, so
the menu walk cannot find them; instead the control registers itself in `ScreenShortcuts` (a
`PaneMenuRegistry`), and opening the overlay reads the entries whose anchor is in the session window
and neither hidden nor clipped away. **A new shortcut on a main-window control uses
`.screenShortcut(title, shortcut)` instead of `.keyboardShortcut`;** one bound by a hidden button,
`.onKeyPress` or `performKeyEquivalent` puts `.listsShortcuts` on the visible element, and its title
says where the focus must be if that matters. Sheets and popovers keep plain `.keyboardShortcut`:
they are windows of their own, which the overlay does not cover.

## External tools

`Sources/FlightDeck/Tools/` runs a shell command template — an editor, a terminal, a git
client, anything the user configures — against whichever session is selected. A tool
(`ToolDefinition`) is a name, an SF Symbol, a command template and an optional recorded
chord. Two ship by default, Editor (`$EDITOR ${cwd}`, ⌘O) and Terminal (a probed terminal
emulator, ⌘T); users add their own in the Tools preferences pane.

The spine: `ToolsMenuController` (the AppKit Tools menu) and `ToolOverlay` (the buttons that
fade in over the terminal) both call `ToolRunner.run(_:store:launcher:)` — the one path that
keeps a menu launch and a button launch from drifting apart. `ToolRunner` reads
`SessionStore.toolContext()`, expands the tool's command with `ToolTemplate.expand`, and
hands the result to a `ToolLaunching` (`ShellToolLauncher` in production), which runs it as
`$SHELL -lc <command>`, detached, with `currentDirectoryURL` set to the resolved working
directory. The login shell rather than a bare `Process` invocation because Flight Deck
launched from Finder has no `$EDITOR` and no user `PATH` — `-lc` sources the profile, so a
template behaves exactly as it would if typed into a terminal.

**`SessionStore.toolContext()` is the only bridge into the tools subsystem.** Every agent
fact it carries — working directory, conversation id, transcript path — comes from
`AgentAdapter.location(for:)`, never from `Session.transcriptDirectory`,
`Session.transcriptPath` or `Session.pinnedConversationID` directly, and nothing under
`Sources/FlightDeck/Tools/` calls `ClaudeSession`. That mirrors why `ClaudeAdapter`
deliberately keeps `encodedProjectDirName` off the protocol: a claude-only path-derivation
detail has no business being reachable from the tools subsystem, or from any future adapter.
`location(for:)` is a required protocol member with no default, so a future adapter cannot
silently inherit another agent's working-directory logic — the compiler makes it answer for
its own.

**The Tools menu's items are AppKit, not SwiftUI buttons**: SwiftUI cannot vary a
`.keyboardShortcut` at runtime, and a user-recorded chord is dynamic by definition. `ToolsMenuController` assigns each
tool's `ToolShortcut` straight onto `NSMenuItem.keyEquivalent` /
`keyEquivalentModifierMask`, which is a plain property and can change whenever the
preferences pane changes it. `MenuKeyEquivalents` covers the new menu with **no change at
all** — it walks the whole main menu and names no specific shortcut, so a Tools item added
after that file was written routes the same way ⌘Q already does.

**The menu itself is SwiftUI's (`ToolsMenuShell`), since 2026-10-09; the items live inside it
(`AppKitMenuSlot`).** See "The menu bar never rebuilds" below. The history, for why: until then
the Tools menu was an AppKit top-level menu, and

**Being AppKit cost one thing, and it was not obvious: SwiftUI pruned the menu back out.**
SwiftUI owns `NSApp.mainMenu` and removes items it did not author, on a reconciliation pass
that runs *after* `applicationDidFinishLaunching`. So installing once always loses — the item
lands correctly between View and Window, and is gone a moment later from that same `NSMenu`
instance. The symptom is not a missing menu but broken shortcuts: with nothing to claim ⌘O,
`SurfaceView.performKeyEquivalent` returns false, AppKit re-dispatches the same event, the
`lastPerformKeyEvent` timestamp matches on the second pass, and the terminal receives a
synthesized keyDown carrying `characters` — a literal "o" in the running agent's prompt.

`ToolsMenuController` therefore observed `NSMenu.didRemoveItemNotification` and re-inserted
the menu a turn after each prune. That healed the shortcuts but not the blink: every
reconciliation removed the menu and put it back, and reconciliations came on every tab switch.

**The menu bar never rebuilds (2026-10-09, the maintainer: "No menu should blink ever").** SwiftUI
reconciles the whole main menu whenever any `Commands` body is re-evaluated — any observed
object publishing, any focused value changing, even with identical output — and removes every
top-level menu it did not author. Measured in bare SwiftUI apps: the old `SessionCommands`
(observing the current project) removed the Tools menu 11 times in 10 switches between two
projects' tabs; a `Commands` observing an object whose output never changes still removed it; a
focused value driving the Run menu or View ▸ Inspector removed it on every plan/terminal switch.
Items inside a menu SwiftUI authored were never removed. So:
- **No `Commands` reads state.** `FlightDeckCommands` (`MenuShells.swift`) is the app's whole
  set, and every member is constant. `MenuBarStabilityTests` fails on any property wrapper in a
  `Commands`.
- **Every stateful menu is AppKit items inside a SwiftUI-authored shell**, kept in place by
  `AppKitMenuSlot` (which still re-checks on every change to the bar, as a backstop): Tools
  (`ToolsMenuShell` + `ToolsMenuController`), Run (`RunMenuShell` + `RunMenuController`),
  View ▸ Inspector (`InspectorMenuShell` + `InspectorMenuController`), and File ▸ New … Session
  (`NewSessionMenuController`, above Add Project…, rewritten in place when the project changes).
  Enablement, checkmarks and the heatmap title are answered by `validateMenuItem`; the Run and
  Inspector items find the plan pane in the key window through `PaneMenuRegistry`, which the
  pane feeds with a `PaneMenuAnchor` view.
- **`scripts/test-menu-bar.sh`** builds a SwiftUI app around the real commands, controllers and
  `RootView`, drives tab, plan, inspector, intake, preference, Settings and window transitions,
  and fails on any removal. It runs as a lane of every full `test-unit.sh`. With the app
  inactive, key-window changes can't be driven there.

**"Configure Tools…" opens Settings by driving SwiftUI's own menu item**, via
`SettingsMenuItem.locate(in:)`, rather than by sending `showSettingsWindow:`. That selector is
the widely-repeated recipe and here it is worse than broken: it **returns true** while opening
nothing, because something in the responder chain accepts it — so any fallback guarded on its
return value is unreachable. `sendAction` can only answer "did a responder accept this?", never
"did Settings open?". SwiftUI's item is wired to a private `menuAction:` on a private
`MenuItemCallback`, so the item itself is the only dependable handle; it is matched on the ⌘,
chord rather than its title, which is localized and was renamed in macOS 13.

Landing on the right pane is a second, separate mechanism: `PreferencesView`'s `TabView` is
bound to `PreferencesStore.selectedTab` with every pane tagged, and the menu sets `.tools`
*before* opening so the first build of the view already has it. `selectedTab` sits beside
`preferences` rather than inside it — that struct persists on every mutation, so a pane stored
there would rewrite `preferences.v1` on every tab click and reopen Settings weeks later
wherever the user last was.

**The overlay's fade is a clock-free state machine.** `ToolOverlayVisibility` owns no clock
of its own — every method takes "now" from its caller, `ToolOverlayModel` — so "fades after
five idle seconds" is a test that runs instantly rather than one that sleeps. It is driven
by one passive local `NSEvent` monitor, `ToolOverlayInputMonitor`, modelled on
`SidebarInputMonitor`: it never consumes an event, so terminal input and hit-testing cannot
change. Mouse movement is available over the terminal at all only because
`Ghostty.SurfaceView.updateTrackingAreas` installs an `NSTrackingArea` with `.mouseMoved` —
record that as a dependency on adapt-copied vendored code: a future re-pull of Ghostty that
drops the flag would break fade-in with nothing here failing to say so.

Command expansion (`ToolTemplate.expand`) is a pure function with three deliberately
distinct rules: a known variable (`${cwd}`, `${transcript}`, …) is substituted and
shell-quoted, so a path with a space stays one argument; a known variable with no value (an
agent that reports no transcript) becomes `''` rather than nothing, so the command cannot
silently absorb its next argument into the empty position; an unknown `${…}` is left
literal, braces and all, and reaches the login shell unchanged — which is what makes
`$EDITOR` and `${HOME}` behave exactly as they would if typed.

`ShellToolLauncher` drains a launched tool's stderr continuously from a background thread
rather than reading it after the fact: a `Pipe` has a 64 KiB kernel buffer, and a child
blocked writing to a full one still reports `isRunning == true`, so an un-drained pipe would
make a failed-but-verbose launch read identical to a successful one. A non-zero exit inside
a 2-second grace window is reported through `ToolLaunchFailureReporting`; still running past
that window counts as success.

## Fleet replication, pairing, and the phone (`FleetKit` / `Sources/FlightDeck/Fleet/` / `Sources/FlightDeckMobile/`)

The spine is live end to end and proven that way: a real client completes a TLS-PSK handshake
against a real listener, takes a snapshot of a live `SessionStore`, follows its mutations,
resumes after a drop and marks a session read — all inside `./scripts/test-unit.sh`.

**The phone chooses fidelity and inspects rounds.** An intake waiting on a fidelity (`awaitingChoice`
or `parked`) shows the four fidelities on the phone's intake screen, triage's recommendation marked
with its reason. A tap asks for confirmation (planning starts paid agent rounds), then sends
`intake.choose` (`FleetCommand.intakeChoose`, `preset` a `Preset` raw value). `IntakeService.phoneChoose`
validates (`unknown_intake`, `intake_moved_on` for anything but those two states, `unknown_preset`,
`no_agents` when a planning fidelity has no agent to run it) and calls `choose(_:preset:)`, the Start
path with the stock `PresetExpansion` config. Read-only rounds inspector: `WireChoice.presets` carries
`PresetExpansion.config(for:available:)` for each fidelity (computed on the Mac against
`availableModels()`, so the phone shows what choosing would run), and `WireIntakeDetail.roundConfig` the
intake's own configuration once shaping, a customized one included (`WireRoundConfig`/`WireSeat`/
`WireModelChoice`, plain values with raw-string policies and personas). **Compatibility:** every new
field is optional and additive. `WireIntakeDetail.choose == true` is the phone's only licence to send
`intake.choose`, because an older Mac drops the socket on an unknown op; without it the phone keeps
"choose on your Mac". A send nobody answers ends at `IntakeCommandModel`'s deadline with a message.

**Clarifying questions are choices.** Triage returns question objects in `questions`
(`StructuredQuestion` in IntakeKit: `single`, `multi`, `toggle` or `text`, with options,
`recommended` ids and `allowOther`); the decoder still takes plain strings. The exchange stores
both: the plain `questions` strings that rounds read, and the objects in `structured`. An agent
that returns only strings, and every intake saved before this, still shows as text questions
(`TriageExchange.presentedQuestions`). A round is named by `TriageExchange.questionsDigest` (its
questions' ids, texts, kinds and option ids), because `retry` clears the exchanges and a fresh
round reuses index 0. The Mac form
(`StructuredQuestionView`) preselects the recommended options, and ⌘↩ sends. `IntakeService.answer(_:structured:)`
turns the answers back into the plain `answers: [String]` that later rounds always read.
**The phone answers over `intake.answer`** (`FleetCommand.intakeAnswer`: `id`, `token`, `round`,
`digest`, `answers: [WireStructuredAnswer]`). `WireQuestions` carries `round`, `structured` and `digest`, and
`WireIntakeDetail.structuredQuestions == true` is the phone's licence to send it: an older Mac drops
the socket on an unknown op, so without the flag the phone keeps "Answer on your Mac for now". The
Mac refuses with `stale_questions` (the round or digest is not the open one's, or it was answered;
the phone says "These questions were answered or replaced." and reloads), `unknown_intake`,
`unknown_question` or `invalid_answer` (incomplete, or an option id the question lacks, repeated,
or on a text question). The phone's Send rules (`WireStructuredQuestion.isComplete`
and `initialAnswer` in FleetKit) mirror IntakeKit's; the Mac stays authoritative. The form
(`StructuredQuestionForm`, driven by `AnswerFormModel`) shows "Sending…" until the intake leaves
`needsAnswers` or the digest changes. The retry token, the form's identity and the kept answers
(`AnswerDraftStore`, UserDefaults, cleared on an acked send) all key on the digest.

**The phone edits rounds.** The inspector is the editor (`RoundEditorView`, over `RoundEditor`) when the
detail has `editRounds == true`, `steer`, and the menus: `roundsMenu` (`WireRoundsMenu`: every agent
the Mac's model menu lists in its order, usable ones with models, per-model effort levels, the account
and pool options and the project default's title, unusable ones with detection's reason; built by
`PhoneRoundsEdit.menu` while choosing or shaping) and, while shaping, `roundsLock` (`WireRoundsLock`: the
roles `ShapingEdit` has locked, `refineDone`/`polishDone`/`freshEyesDone`, the tape's extend/trim counters
and floors, and `editable`, false with "Pause to change agents." while a round runs). A role's own account
rides as `WireModelChoice.accountKey` (`AccountChoice.key`) beside the name. The phone edits a copy
(`RoundDraft`: the edit and the config it was made from) and sends the whole thing:
`intake.start` (`intakeStart`, sibling of `intake.choose` so an older Mac drops the socket rather than
starting the stock config and ignoring the edit) from Start while choosing, and `intake.rounds`
(`intakeRounds`) from Save while shaping. `IntakeService.phoneStart` and `phoneRounds` read the wire
config as a `RoundConfig` (`PhoneRoundsEdit.roundConfig`, nil for anything this build cannot read), refuse
a `base` that is no longer the Mac's config as `rounds_changed` ("The plan changed — reopen it and try
again."), refuse a config the phone's editor could not have made (`invalid_config`: another drafter
count, an unknown agent, a negative or absurd round count, an agent not usable now), then run
`beginShaping` exactly as the Mac's Start does or `saveRoundConfig` exactly as its editor's save does.
A shaping refusal is the Mac's own sentence in the `err` code after `RoundsRefusal.prefix`
("refused: The reviewer already ran, so it can't change."), and so is an unsaved edit held on the Mac.
Compatibility: all additive; `editRounds` is the licence to send either op, and a phone without the
menu, or against a Mac without the flag, keeps the read-only inspector.

**Files a request names outside its project.** Planning reads the project and the intake's own files only,
so `IntakeService.capture` (the one capture the Mac's Triage, the phone's `intake.create` and the CLI all
use) first asks `NamedPaths.outside` for the absolute and `~/` paths in the intent that exist on disk and
resolve (realpath) outside the project; a path that does not exist, a relative one and the project's own are
ignored. Any hit refuses the submission with code `named_paths_outside`, creating nothing (the phone's id and
token stay unused). The `err` frame's `message` lists each path and says to resubmit with
`--allow-named-paths`; the connector's ack path keeps only the code, so it carries the sentence on the code
(`NamedPathsRefusal`) and the phone reads the paths back. `intake.create` takes an optional
`allowNamedPaths` (omitted when false; an older Mac never refuses, so never prompts for it). Allowed, the
real paths persist on the intake as `Intake.namedPaths` (omitted when empty) and every planning seat
(round seats via `RoundExecutor.attempt`, triage, ask threads, re-estimate) carries them read-only:
folders in `readableDirs`, files in `HeadlessRequest.readableFiles`, which the sandbox grants as a literal
`FILE` (never its folder) and Docker binds as a single read-only file. The micro-VM can only share
folders (virtiofs), so a named file there shares its parent folder, read-only. A CLI's own `--add-dir`
can only name a folder, so a file's parent is passed to it; the sandbox keeps the grant to the file. The
planning prompt lists the paths (`NamedPaths.promptSection`). The visual-drafting job does not get them.

**The phone runs.** It takes a code off the Mac's screen — scanned, or twelve characters typed —
finds the Mac over Bonjour or by racing remembered addresses, and shows the running fleet in the
terminal's own idiom: one project section per open project, one row per session, renamed, marked
read and closed from either side, with the conversation itself readable and answerable. It has
paired against a real Mac from both a simulator and a real handset, and
`./scripts/deploy-phone.sh` installs and relaunches it on the device.

What that does and does not settle is worth being precise about, because this paragraph used to
say "has never been run" and the correction is not "so it is proven now":

- **Its logic is tested.** `FlightDeckMobileTests` is an app-hosted suite on a simulator
  covering the phone's decision-making — the typed-code field, `FleetModel`'s orderings, the
  status vocabulary, how a body is split into segments, what a quotation puts in the composer.
- **Its appearance is not, and cannot be.** That process has no window: nothing there lays out,
  draws or taps a view. See [MOBILE-UI.md](MOBILE-UI.md) for what follows from that and how to
  look at a change anyway.
- **Everything below the UI is covered by the macOS suite**, because it deliberately lives in
  `FleetKit` — including real sockets, a real handshake and real loopback runs.

`docs/MOBILE.md` carries the checklist of what only a device on a real network can confirm and
says plainly which parts are least proven. Plan 2 built the phone and the pairing
UI on top of the spine Plan 1 built (Plan 1:
`docs/superpowers/plans/2026-08-19-fleet-replication-spine.md`; Plan 2:
`docs/superpowers/plans/2026-08-19-fleet-pairing-and-ios.md`). The manual checklist for what
only a real device on a real network can prove is [docs/MOBILE.md](MOBILE.md). Three modules:

- **`Sources/FleetKit/`** — the wire types (`FleetSnapshot`, `WireProject`, `WireSession`), the
  delta vocabulary (`FleetEvent`), snapshot application, the replay fold, a hand-written frame
  codec, the TLS pre-shared-key parameters, both socket halves (`FleetSocketServer`,
  `FleetClient`), the pairing payload (`PairingPayload`) that the QR encodes, the typed code
  (`PairingCode`) and the pairing channel that carries it (`Pairing/`, over the SPAKE2 wrapper
  in `SPAKE2/`), and the phone's Keychain-backed pairing store (`KeychainPairedMacStore`) and
  network-discovery connector (`FleetConnector`). It imports only `Foundation`, `Network`, and
  `Security` — never `AppKit` — and that boundary is enforced mechanically, not by convention:
  the same source directory
  is also compiled as an iOS target (`FleetKitiOS` in `project.yml`, checked by
  `scripts/build-ios.sh`), so a stray `import AppKit` fails that build immediately rather than
  surfacing later as a phone-side compile error nobody is watching for.
- **`Sources/FlightDeck/Fleet/`** — the desktop side. `FleetProjection` is a pure read of
  `SessionStore` into wire shape. `FleetReplicator` mirrors the fleet from `SessionStore`'s
  event log and holds a bounded ring for replaying across a reconnect. `FleetService` is the
  only type that knows both a `SessionStore` and a socket — deliberately: `FleetSocketServer`
  stays testable with no store, `SessionStore` stays testable with no network, and everything
  that needs both is here where it can be read at once. `PairingArmer` is a pure state machine
  over an injected clock holding the one-slot-at-a-time arming window; the Devices tab
  (`Sources/FlightDeck/Preferences/UI/DevicesSettingsTab.swift`) is the only place a user can
  arm pairing, see who is attached, or revoke a device.
- **`Sources/FlightDeckMobile/`** — the phone app. `FleetModel` owns a `PairedMacStoring` and a
  `FleetConnector` and is the only thing either screen talks to; `PairingScreen` scans a QR (or
  takes a typed code, the only route that works on a simulator) and adopts it, `FleetListScreen`
  renders the replicated fleet. Most of `PairingScreen.swift` is its QR scanner
  (`AVCaptureSession` wrapped in a `UIViewRepresentable`), whose teardown path — stop the
  session, clear the delegate, let `deinit` run — took three review rounds to get right; see
  [docs/MOBILE.md](MOBILE.md) for what that history means for the manual checklist.

**The event log, and the drift assertion standing in for encapsulating it.** `SessionStore`
emits a `FleetEvent` for every change to `repos`, `statuses`, or `unreadIdle` (`unreadIdle` now
has a single private writer, `setUnread`, for exactly this reason), and `FleetReplicator` folds
that log into the mirror it hands a connecting client and the ring it replays across a gap.
Nothing in the compiler stops a future mutation site from touching one of those three fields
without recording its event, and the failure is not a crash — it is a client left silently and
permanently wrong until it happens to reconnect. Until `SessionStore`'s fleet state is
encapsulated behind a type whose every mutator records for itself (designed, deliberately
deferred:
[specs/2026-08-18-fleet-state-encapsulation-design.md](superpowers/specs/2026-08-18-fleet-state-encapsulation-design.md)),
`FleetReplicator` runs a `#if DEBUG` check after every batch — fold the log, project the store
fresh, and assert the two agree. It is an interim measure, not the design, but it is not
decorative either: it caught five real defects during this plan's own execution. It must not be
removed before the encapsulation replaces it.

**Conversation history is pulled, not pushed, and it does not ride the event log.** Fleet state
is pushed because it is small and every client wants all of it; a transcript is bulk that only
the one client looking at that session wants. So a phone *asks*: `ClientFrame.req` carries a
`FleetRequest.timeline` with a `TimelineAnchor` (`latest` / `before(cursor)` / `after(cursor)`)
and a record limit, and `ServerFrame.page` answers with the mapped items on the same `cid` —
deliberately carrying no `seq`, because a history fetch must not move the resume point a client
hands back on its next `hello`. Scrolling up through an hour of transcript therefore cannot
change where a reconnect resumes. Cursors are byte offsets at line boundaries in the agent's own
transcript, opaque to the client, which only ever echoes back a `start` or an `end` it was
given. `TimelinePage.reset` is the file-level analogue of the wire's `seq_too_old`
re-snapshot: the transcript that cursor came from was replaced, so every item id the client
holds — ids *are* offsets — now names a different record, and it must discard and re-fetch.
The path is `TranscriptPager` (which bytes), the per-agent mapper (`ClaudeTimelineMapper`,
`CodexTimelineMapper`, turning lines into `TimelineItem`s), `TimelineReader` (composing them
under a page byte budget), and `TimelineService`, which resolves a tab id through `SessionStore`
and runs the read off the main actor — a page is file I/O, and parsing it on the main thread
while an agent is producing output is a visible stall in the Mac's own UI. `FleetService` wires
that to the socket in `wireHandlers()`. **Nothing in that path writes to the store**, which is why the
timeline needed no `FleetEvent`, no broadcast, and left the drift check above with nothing new
to guard. `TimelineLoopbackTests` is the end-to-end proof: a real service over a real socket
answering a real client out of a real file on disk, including the second page fetched from the
first page's cursor.

**A paired phone's `timeline.page` and `file.read` do not wait for the main queue.** Under load
(2026-12-23: ~63 on 18 cores) reaching it took 3-15 s. `SessionStore` keeps `PhoneReadFacts`, a
locked copy of each tab's agent, transcript and relative-path bases, which `PhoneReads` answers
from on a background queue; the reply goes through the same socket-queue closure as any other.
The copy is replaced inside the `didSet` of `repos`, of the agent attachments and of the adapters,
and on an account change (emptied first, since `$preferences` fires before the value lands), so it
holds what the store holds; a change still queued on main is missing from both. grok's transcript
is resolved by the reader, because its directory appears on disk without any change to the store.
Only a success is answered from the copy: a missing tab or a refusal of any kind asks the main
actor as before. A local control-socket caller always takes the main path, where `ControlScope`
is checked. Every other request and command still hops, and a phone's that waits over 250 ms to
get there is logged (`check=main_wait op=… ms=…`, the case's name only). `PhoneReadsTests` blocks
main and reads over the socket.

**The phone talks back, and what it sends is held until the Mac confirms it.** A prompt typed
on the phone goes as `FleetCommand.prompt` carrying a client-minted token; `SessionStore`
dedupes on that token and queues the text until the agent's input box is free, so sending
mid-turn — which is when someone reaches for their phone — is the ordinary case rather than a
refusal. Until the Mac echoes the turn back as a `FleetEvent`, the message sits in
`PromptOutbox` above the composer, dimmed: it is not in the conversation, because the
conversation is what the agent has actually written. **Nothing is set optimistically anywhere on
this screen** — the same rule covers marking a session unread — because a row that appears and
then vanishes when the Mac disagrees is worse than one that takes a moment. `ack` means
dispatched, and the outbox retires a row on exact string equality with the turn that comes back,
so anything that rewrites a draft on its way out would strand it. **`reconcile` sees only what the
feed holds**, so a message filed before the feed had read anything (the first message to a new
tab, whose transcript claude has not written yet) or against a feed later thrown away (`reset`, a
replaced file) has no place in the transcript: the next read is a `.latest` page, and a turn more
than a page above it is never read forwards. `PromptOutbox.turnMayBeAbove` says when that can be
so, and the screen model reads older pages (`olderOwedToOutbox`) until the turn retires the entry,
the feed reaches a record stamped more than `clockAllowance` before the send, or the top.
`AskUserQuestion` is the same
shape in the other direction: an open question replicates as `OpenPrompt`, the phone draws it as
a card with one button per option, and `FleetCommand.answerPrompt` sends the choice.
`PhonePromptLoopbackTests` and `AnswerLoopbackTests` are the end-to-end proofs.

**A prompt spoken to a busy agent is typed at once, and a lost one is announced.** Voice prompts
take the same queue as typed ones; `SessionStore.flushPromptQueue` no longer holds a voice prompt
until the tab is idle (it lost them at `phonePromptWindow` behind a long turn). The voice marker is
written only when the main agent read idle as typing started (`agentActivity`, so background
subagents do not count, unless claude itself reports the tab as waiting while they run). claude often attaches a mid-turn prompt to the running turn without firing
`UserPromptSubmit`, so a marker written then would wait for, and condition, the next prompt typed at
the desk. As a backstop the hook deletes and ignores a `UserPromptSubmit` marker older than 60 s
(`VoiceTurnMarkers.promptLife`); a `PostToolUse` marker has no age limit, since a tool call can run
for minutes. So the reply to a mid-turn prompt is not conditioned, and may be read at the wrong
moment, until the control tower ships
(docs/superpowers/specs/2026-12-16-voice-control-tower-design.md). The phone keeps what it said
for each spoken prompt (`VoiceSession.spokenPrompts`, in memory only) until the Mac types it, refuses
it, or sends `promptExpired`, and says "<session> never got your message" for an expiry. A send that
failed with a disconnect or timeout keeps its record, because the Mac may still drop the prompt
later; one the Mac refused (`err`) does not. A session leaving the fleet keeps its records too: a
close and reopen restarts it under the same id with its queue intact. Records older than 30 minutes
are dropped. A never-delivered line counts as said once it starts playing (`VoiceSession.unheard`);
one that was cut or dropped before that is said at the next turn on.
**"Read it"** (`VoiceCommander.read`) reads, in this order, the plan under review (`SpokenText.planChunks`: headings,
list items, tables and fenced code turned into sentences, about 40 words a chunk), else the open
question or permission request, else the last reply. "Read more" continues the chunks of what is
still open. A fetch that lands after the plan closed or was replaced, or after the session stopped
waiting, reads whatever is open now, at most twice in a row. "Read it" always says something: "Not
connected." with the link already down, "No session in focus." when the session left during the
fetch. When the link drops during a fetch the connector fails the fetch before it reports the loss, so the
person hears "I couldn't get the text", and "Lost the Mac." unless the redial beats the next
connection check.

**A message that disappears is reported, and the report can start an agent.** The outbox knows
when a send stalls; `LostMessageDetector` (FleetKit, pure, injectable clock) turns that into
reports, one per entry per stage. `noAck`: still `.sending` after 30 s, or the link died with
the frame in flight. A send `FleetConnector` refused for want of a link (`.disconnected` before
`sendPrompt` returns, origin `.offline`) is not reported: it never left, and the reader is told
"wasn't sent" with a retry. `neverDelivered`: acked, but no `promptTyped` after the session has been idle or
waiting for 60 s unbroken (the Mac legitimately holds a prompt through a busy turn, so busy time
proves nothing) or after 15 min in any state. `neverApplied`: typed, but `reconcile` has not
retired it 90 s later. `failed`: the Mac itself refused (`err`, `promptExpired`). Time with no
link counts against nothing. Each report (`LostMessageReport`: token, session, stage, text length
and first 200 characters, the timestamps of each transition, activity, connection, app build)
travels as `FleetCommand.reportLostMessage`, op `client.lostMessage`, under a token minted once
per report so a resend is free. `FleetModel` keeps at most 50 unacked reports and resends them
on each connection; **an older Mac drops the socket on this op**, so it stops after the link has
died twice with a report on it. On the Mac, `LostMessageService` acks, dedupes on the token, and
appends every report to `lost-messages.jsonl` beside `sessions.json` (and os_log) whether or not
anything else happens. If an open project is the Flight Deck repo (directory named `flight-deck`,
or a git remote containing it: `LostMessageDispatchPolicy.isFlightDeckRepo`) it opens a claude tab
there and types a prompt carrying the whole report, asking the agent to find the root cause and fix it on a branch.
At most one agent per (session, stage) per 30 minutes and three an hour overall; a suppressed
report is logged with the reason. Tests: `LostMessageDetectorTests`, `LostMessageWireTests`
(FleetKit), `LostMessageDispatchTests`, `LostMessageServiceTests` (app),
`LostMessageReportingTests` (phone).

**Requests carry the things that are not state at all.** The pulled channel described above is
not only for history. The phone's New Session menu is the other user of it: its rows come from
`NewSessionAffordance.menu` — the same function the desktop sidebar draws from, so the two
cannot disagree about which agents appear, in what order, or which account is ticked — and they
are answered on a `cid` rather than replicated. They have to be. Menu rows derive from
preferences, preferences emit no `FleetEvent`, and a snapshot field built from them changes the
fleet with nothing recorded, which is exactly what the drift assertion above catches; an earlier
implementation put them in `WireProject` and failed three Mac tests for that reason. Rows are
identified by agent plus **position** among that agent's accounts, never by an account id, for
the reason the next paragraph gives, and the Mac re-resolves that position — validating the
agent — when a row comes back. [NETWORKING.md](NETWORKING.md) has the full recipe for adding a
command or a request, including both of those traps.

**Accounts are deliberately not fleet state.** An account *is* a config directory —
`CLAUDE_CONFIG_DIR` / `CODEX_HOME`, where that login's credentials live — so `WireSession`
carries no account field and `FleetProjection` never reads `Session.accountID`, not even as an
opaque id. The wire already refuses `transcriptDirectory`, `transcriptPath` and
`pinnedConversationID` for the weaker reason that they are Mac path details; a config home is
the credential-adjacent case of the same rule, and `FleetAccountEmissionTests` pins it against
the serialized snapshot rather than field by field so a later addition to `WireSession` cannot
quietly reintroduce it. Nothing is lost by the omission: `accountID` is stamped once at
creation and never mutated, so there is no account change for an event to describe, and a
client that cannot open the Mac's filesystem has nothing to do with a home path anyway.
The one thing a phone *can* see is second-order — an orphaned tab (its login deleted between
runs) is restored but never launched, so it replicates as a session with `activity: nil`,
exactly like any other tab with no agent process behind it.

**One socket carries everything, because there is no HTTP tier to split it across.**
Network.framework has no HTTP server, and a listener carrying `NWProtocolWebSocket` can only
accept or reject a connection whole — there is nothing to route a request to within it. So one
WebSocket per attached client carries authentication, the connect-time snapshot, every live
event, and every command in both directions. `ack` means a command was *dispatched*, not that
it completed: typing into a pty has no delivery confirmation, so the observable effect always
arrives separately, as the same northbound `FleetEvent` a local mutation would have produced.

**TLS-PSK is the whole authorization story.** Pairing mints a `FleetDeviceKey` — 32 CSPRNG
bytes per device slot — and the listener registers every currently-paired key up front; the TLS
handshake itself is the credential check, with no separate token or login layer above it. Two
things about it cost real time to discover and are not documented anywhere but code comments:
Apple's PSK support is the **TLS 1.2** ciphersuite family
(`TLS_PSK_WITH_AES_128_GCM_SHA256`) — `sec_protocol_options_append_tls_ciphersuite` is
mandatory, and pinning a minimum TLS version of 1.3, which reads as obvious hardening, silently
breaks PSK instead, because the handshake then offers no suite the peer can agree to and simply
hangs. And a refused handshake presents as *silence*, not a `.failed` state: Apple drops a
mismatched identity rather than sending an alert, which closes off an identity oracle but means
"wrong key" and "network trouble" look identical from the client's side. One listener can hold
several devices' keys at once and picks the right one per connection from the PSK identity —
this was the plan's central open question, now verified, so revoking one device (delete its
slot's key, restart the listener) does not disturb any other paired device.

**Pairing is two paths onto one 2-minute window.** `PairingArmer.arm` mints a fresh
`FleetDeviceKey`, opens a 120-second window, and hands back a single `ArmedPairing` carrying
both presentations of it — a `PairingPayload` for the QR and a `PairingCode` for typing — as one
value, so a sheet cannot draw one window's code beside another window's QR. The QR is `FD2-`
plus Crockford base32 of a packed byte record: version, slot, the 32-byte key, one IPv4
endpoint, and the Bonjour instance name and display name length-prefixed. That is 98 bytes and
161 characters where v1's `flightdeck1:` base64url JSON was ~270, which measures as 45 QR
modules against 65 — the packing is what paid, not the alphabet. Both names stayed in it
because the phone learns neither anywhere else: `FleetSnapshot` carries no Mac identity at all,
and `FleetConnector` re-finds its Mac by matching Bonjour results against exactly that instance
name. The version digits are checked before any byte is decoded, so a code from a newer Mac is
refused as *too-new* rather than as *damaged* — the two failures send the user in opposite
directions. The window is enforced by the armer itself, not by the UI:
`PairingArmer.claim(slot:)` re-checks `armedUntil` against its own clock, so a code that expires
unscanned stays refused even if the sheet displaying it is still on screen.

**The window closes in exactly one place, and that is a rule with a scar behind it.**
`PairingArmer.clearPending()` is the only writer that nils `pending`, and it fires
`onWindowClosed`; `FleetService` hangs the pairing listener's teardown off that, which makes
"the listener's lifetime is the window's" mechanical rather than a convention. The enumerated
version — a teardown call beside every route that ends a window — shipped first and missed the
QR path, because that route clears `pending` inside an `if` whose second condition can fail
independently. A completed QR pairing left its listener up, and its code a live key, for the
rest of the window. The Mac advertises `_flightdeck._tcp` over Bonjour
(`NSBonjourServices`, `NSCameraUsageDescription`, and `NSLocalNetworkUsageDescription` are all
declared in `project.yml` — macOS 15+ and iOS both gate their respective access behind a user
prompt, and an app with no usage description never gets to show it, so the failure is silent
rather than a crash); the phone's `FleetConnector` finds the Mac by racing Bonjour resolution
alongside every endpoint the payload carried, live or dead, and keeps whichever answers first —
which is what roaming across Wi-Fi and cellular falls out of, with no stable hostname assumed
anywhere.

**Paired-device state is deliberately not the same shape on both sides.** The Mac keeps
`[PairedDevice]` — including a device's key — in `Preferences`, persisted as JSON in
`UserDefaults` alongside every other preference; the phone keeps one `PairedMac` in a single
Keychain item (`KeychainPairedMacStore`), updated in place rather than deleted-and-re-added so
there is never a window with no pairing on disk (`PairedMacStore.swift` has the reasoning
comment on why that shape was tried first and rejected). The Mac's copy is not Keychain-grade;
see docs/FOLLOWUPS.md.

**The typed code is that second path, and it has its own socket.** `FleetKit` links a vendored
BoringSSL, for exactly one function: SPAKE2, a password-authenticated key exchange CryptoKit
does not have. Hand-rolling one is not on the
table — the ways a PAKE goes wrong (point validation, transcript binding, non-constant-time
comparison) do not announce themselves in tests, and BoringSSL's implementation is the one
Chrome and Android ship. `vendor/boringssl` is a submodule, built by
`scripts/build-boringssl.sh` into the git-ignored `vendor/boringssl-artifacts/` — the same
arrangement `vendor/ghostty` already uses; see "Vendored layout" below.
`Sources/FleetKit/SPAKE2/BoringSSLShim.h` and its `module.modulemap` expose only SPAKE2 to
Swift, because importing `curve25519.h` directly would drop the whole of BoringSSL's namespace
into `FleetKit`, none of it reviewed for use here.

SPAKE2 itself produces keying material and **nothing else** — BoringSSL performs no key
confirmation, and a wrong password does not fail: it silently derives a different key.
`PairingSecrets` (`Sources/FleetKit/SPAKE2/PairingSecrets.swift`) exists to close exactly that
gap — an HKDF-derived confirmation value and sealing key, both bound to the transcript so a
proof or a sealed device key captured from one pairing window cannot be replayed into another —
and until both sides' confirmations match, nothing derived from the exchange may be trusted or
acted on. That is also what gives a three-attempt budget something to count: without an
explicit confirmation step, the Mac has no way to tell a typo from a correct pairing.

The code itself (`PairingCode`, `Sources/FleetKit/PairingCode.swift`) carries 55 bits of
entropy, and **that is not the security boundary — the attempt limit is.** Three online
guesses against 55 bits is roughly 1 in 10¹⁶ per window; SPAKE2 is what makes that the *only*
path available, by denying an offline one. Without it, a code this short used directly as a
transport credential would be recoverable offline by anyone who captured the handshake, with
unlimited time and no attempt limit to bound the search. `PairingCode` is deliberately not
derived from or mixed into any other secret on the wire — see the reasoning comment on its
`secret` property — so shortening it costs nothing else.

**The socket it runs on is deliberately not the fleet listener.** A PAKE runs *before* any
shared secret exists, so carrying it on the fleet listener would mean accepting unauthenticated
handshakes there — letting anyone on the LAN consume that listener's pending pool during every
window, and turning "a bootstrap connection must never send `hello`" into a check somebody has
to remember to write. `PairingListener` (`Sources/FleetKit/Pairing/`) exists only while a window
is armed, advertises `_flightdeck-pair._tcp` so its presence *is* the announcement that a Mac is
pairable, and speaks a vocabulary with no `hello` and no `cmd` in it: application code is not
reachable from it because it is not there. Its TLS-PSK is a **public bootstrap key compiled into
both binaries**, which buys no confidentiality and is not meant to — the device key crossing it
is sealed under the SPAKE2-derived key and would be equally safe in the clear. What the PSK buys
is that no unauthenticated frame parser sits on the wire in plaintext. Deriving that PSK from
the typed code is the obvious-looking improvement and would destroy the design: it would hand a
passive observer an offline attack on the 55 bits SPAKE2 is there to protect.

The budget that makes 55 bits safe is **three guesses, per Mac, per window**
(`PairingListener.maxAttempts`), and only a mismatched confirmation spends one: a frame that is
not a curve point at all, a confirmation with no exchange behind it, and a code that fails its
checksum on the phone all cost nothing. Per-Mac rather than global is load-bearing —
`PairingRunner` walks discovered Macs one at a time, so a user with two on the LAN must not
exhaust the budget on the right one by trying the wrong one first. The phone's half is
`PairingBrowser`, `PairingRunner` and `PairingInitiator`; the whole exchange is covered against
real sockets on macOS, and **has now run on iOS** — a typed-code pairing from a simulator and
from a handset, against a real Mac. The QR path still has no simulator coverage for the obvious
reason that a simulator has no camera. See [docs/MOBILE.md](MOBILE.md) for the checklist, and
[NETWORKING.md](NETWORKING.md) for what a cross-process run does and does not prove — the
distinction matters here more than anywhere else in the codebase.

### Local control socket (`flightdeck` CLI)

Design: [specs/2026-09-24-flightdeck-cli-design.md](superpowers/specs/2026-09-24-flightdeck-cli-design.md).
A second, independent `FleetSocketServer` instance — `FleetService.localServer` — listens on
a unix socket at `<state dir>/control.sock` (`control-debug.sock` in a Debug build, so the two
builds never fight over one path) and speaks exactly the phone's frames (`ClientFrame` /
`ServerFrame`) through the same `onHello`/`onCommand`/`onRequest` closures the paired instance
uses. **Same server type, separate instance, never a second listener on the phone's**: the
phone instance's `stop()` — which every arm, expiry and revocation reaches through
`reloadKeys()` — cancels every connection it holds, and sharing an instance would drop every
`flightdeck tail` whenever a phone paired or was revoked.

**Not WebSocket.** `NWProtocolWebSocket` over a `.unix(path:)` endpoint aborts the client with
`ECONNABORTED` before `.ready` (probed 2026-09-24, recorded in the spec). `FleetSocket.lineParameters()`
builds newline-delimited framing instead, via `FleetLineFramer` (an `NWProtocolFramerImplementation`
that splits on `\n` and fails the connection over `TimelineLimits.maximumMessageSize`, so a peer
that never sends a newline cannot grow the receive buffer without bound). It accumulates each read
into its own per-connection buffer: `parseInput` only exposes one socket read (8 KiB), so a framer
that waited in place for a newline hung on every line longer than that — every snapshot of a real
fleet. Everything above the
transport — frame types, handlers, the event/timeline/request plumbing — is unchanged; only
`FleetSocketServer.startLocal(path:)` (server side) and `FleetClient(localCaller:)` /
`connect(toLocal:lastSeq:)` (client side, used by the CLI) dial line parameters instead of
TLS-PSK and WebSocket. A local client claims no capabilities unless its command needs them: `FleetClient(localCaller:caps:)` is given `flightControl` and `swarm` by the `flightdeck intake` and `swarm` verbs, because the Mac withholds `project.intakes` and `project.swarm` events from a peer without them and `intake wait` is driven by those events (every other command, `tail` included, sees the stream it always did). Authorization is the filesystem: the socket file is `0600`, and by
default it sits inside `~/Library` (0700), which is the real boundary — the mode is set after
bind, so for a moment the file has only the umask's. A `-FlightDeckStateDir` outside
`~/Library` relies on the mode alone, which is why a failed `chmod` fails `startLocal` rather
than leaving the listener up. `NWConnection` exposes no descriptor to run
`getpeereid` against, the same argument `AnswerTriggerSocket` already makes for the answer
trigger. A live socket file is refused (`FleetSocketError.inUse`), never unlinked, so a second
app instance sharing the state directory cannot steal the first one's path; a dead file is
unlinked and rebound.

**A local connection is invisible to everything phone-shaped**, by construction rather than by
filtering: `FleetAttachment.isLocal` and `.caller` are set only by the local instance (a phone's
own `caller` in `hello` is ignored), and `attachedSlots`, the prompt-lifecycle client counts,
and `phoneRequest` are all sourced only from the paired instance's attachments. A local `viewing`
is acked and dropped rather than recorded, so `flightdeck tail` never lights the phone's presence
badge.

**`ControlEnvironment`** (`Sources/FlightDeck/Fleet/ControlEnvironment.swift`) is the socket's
address and a tab's identity on it. `FlightDeckControlSocket` (UserDefaults, default **on**,
read once at launch like `FlightDeckAnswerTrigger`) gates whether `FlightDeckApp` starts the
local listener at all. Every tab Flight Deck launches gets three environment variables — set in
`SessionStore.launchEnvironment` on the adapter's own half, so a Shell pane cannot override
them:

- `FLIGHT_DECK_SESSION_ID` — the tab's UUID.
- `FLIGHT_DECK_CONTROL_SOCKET` — the absolute path, so a tab always reaches the instance that
  launched it, even when a Debug and a Release build share one state directory.
- `FLIGHT_DECK_CALLER` — `<session-uuid>.<hex HMAC-SHA256(secret, session-uuid)>`. **Derived,
  not minted and stored per launch**: a detached (fd-abduco) session outlives an app relaunch
  and keeps the environment it was launched with, so a freshly-minted token would go stale in
  every surviving tab after a restart. The 32-byte secret lives in `FlightDeckControlSecret`
  in `UserDefaults`, generated once and read back thereafter, so re-deriving the token for a
  given session id always agrees with what was handed out at launch.

**Two requests act on the caller's own tab: `account.list` and `account.switch`**
(`Sources/FleetKit/AccountControlWire.swift`; `FleetRequest.accountList` / `.accountSwitch`,
answered by `ServerFrame.accountChoices` / `.accountSwitched`; local callers only, a phone gets
`out_of_scope`). `list` answers the tab's agent's choices — the current account id, the project's
assigned pool, each pool in Settings order with its members nested, then the accounts in no
pool, each with email (when known), headroom state and `isCurrent`. `switch` answers
`{ ok, message, to? }` synchronously and schedules the move (see "Smart sleep moves the lease").
`flightdeck account list [--json] [--session S]` and `flightdeck account switch TARGET… [--session S]`
default to `self` and print prose to a pipe unless `--json` is given; a refusal is exit 1 with the
message on stderr.

**A third request, `account.pick`** (`FleetRequest.accountPick(session:)`, answered with the same
`.accountSwitched` frame, local only, scoped exactly like `account.switch`), asks the app to show
its own account picker over the tab. `SessionStore.requestAccountPick` refuses what
`requestAccountSwitch` would (in the same words, opening nothing), otherwise selects the tab, sets
`accountPickRequest` and answers at once with `Choose an account in Flight Deck.`. `RootView` presents
`AccountPickerSheet` from that state (`.sheet(item:)`, like the swarm launch sheet): pools with
their members indented, then the unpooled accounts, each with its fullest usage window, the current
account marked and not a choice, Esc closing it; a row calls `requestAccountSwitch`, so the move is
the one above. `flightdeck account pick [--session S]` is its verb. This is the menu that
codex and grok get, since neither can draw one.

**`flightdeck account prompt-hook --agent codex|grok`** (hidden from help; `AccountPromptHook`,
`AccountPromptHookEntry`) is what those agents' hooks run. It reads the payload's `prompt`, matches
the trimmed text against `^[/$](flightdeck-)?switch-account([ \t]+(.*))?$` on one line (anything else
exits 0 and prints nothing: the prompt goes through), finds the tab, runs `account pick` (no
argument) or `account switch -- <argument>` through the ordinary `CLIRunner`, and BLOCKS the prompt
with the one-line answer: grok stdout `{"decision":"block","reason":…}`, exit 0 (the transcript
shows `Prompt blocked by global/flightdeck: …`); codex the message on stderr and exit 2 (never an
empty stderr, which codex counts as a failed hook; the TUI shows `Blocked by hook`). The model
never sees the command. It exits 0 silently when the app is not running (exit 69/77), no tab
resolves, or nothing answers within 10 s, so the same agent run outside Flight Deck is
unaffected.

*Finding the tab.* grok's hook inherits the tab's environment: `FLIGHT_DECK_SESSION_ID`. Codex's runs
inside the shared app-server, whose environment is whichever tab started it, so its token may be a
closed tab's or an earlier run's. The verb drops `FLIGHT_DECK_CALLER`, presents the payload's
`session_id` (the codex thread id, which is the tab's pinned conversation) as `CODEX_THREAD_ID`,
and asks `whoami`; the app maps thread to tab as it already does for a command codex ran
(`ControlCallerHello`, `SessionStore.codexTab`). The script gets the CLI and the control socket as
arguments (`prompt-hook.sh codex CLI SOCKET`), because a daemon's environment has neither.

*Codex trust.* Codex runs a hook only once `$CODEX_HOME/config.toml` holds
`[hooks.state."<key>"] trusted_hash` for it, and a session-flag hook is never trusted by itself;
untrusted, the TUI asks the user to review it. After `thread/start` and `thread/resume`
`CodexAdapter.trustHooks` reads `hooks/list {threadId}`, takes the entries that are
`source: sessionFlags`, command hooks running exactly Flight Deck's command and not yet
`trusted` (`CodexSwitchAccountHook.trustEdits`; no other hook, the user's own included, is ever
trusted; a guided thread's two guide hooks are, in the same write), and writes the key's `currentHash` with `config/batchWrite` and `reloadUserConfig: true`,
which applies to the already-loaded thread with no restart (probed on codex-cli 0.167.2). The hash
depends only on the handler, so after the first thread `hooks/list` says `trusted` and nothing is
written. A thread that was already loaded in the daemon when the app started keeps the config it
was loaded with (resume overrides apply only on load), so its hook arrives with the next load; the
skill covers the gap. grok: after a block it may draw a card under the prompt (`1 Edit`, `2 Resend`,
`3 Discard`); `SessionStore.dismissGrokBlockedPromptCard` watches the tab's screen for about three
seconds after any `account.pick`/`account.switch` on a grok tab and, only while that card is up,
sends `3` as a key and, only if the card is still there, Return. It reads and sets no focus, so it
does not fight the picker sheet. The bundled Claude plugin's mod (`Resources/ClaudePlugin/hooks/switch-account.tsx`,
named in `hooks.json` `modules`) registers a bare `/switch-account` only in a tab that has
`FLIGHT_DECK_SESSION_ID` and `FLIGHTDECK_CLI`, calls those two verbs, and draws a pane of
`Button` rows (pools, their members indented, then unpooled accounts) for the bare form. Its tests
are `hooks/switch-account.test.ts` (`claude plugin test Resources/ClaudePlugin`); the folder is
copied whole into the bundle and the materialized copy, and `PluginReload` fingerprints every file
in it, so adding the module needed no change to either.

**`ControlScope`** (`Sources/FlightDeck/Fleet/ControlScope.swift`) is the pure policy `FleetService`
checks before `apply`, for local callers only — a paired phone is always fully privileged, and
a human shell that presents no `caller` token is never scoped either. The preference
`FlightDeckAgentControlScope` (`ControlScopeLevel`: `full` default · `ownSession` · `readOnly`)
is read fresh on every command via `FleetService.scopeLevel()`, so the Preferences picker (the
Devices tab's "Command Line" section) takes effect immediately, with no listener restart. A
token that fails to verify is `.invalid`, not `.human` — it fails closed under a scoped level
rather than falling back to a human's trust. `account.list` only reads; `account.switch` is a
write that belongs to its tab (`.ownSession` allows it only when the token's session is the
request's). Refusal is `err(cid, "out_of_scope")`. **This is a
guardrail, not a sandbox**, and both the preference caption and the code comments say so: any
process running as the user can already read the environment or the defaults domain and mint
its own token.

Flight Control has a second preference, `FlightDeckAgentFlightControlScope`
(`FlightControlScopeLevel`: `followsLevel` default · `ownProject` · `readOnly`), because the
levels above are all-or-nothing for intakes and swarms (no session owns an intake). It binds
session callers only. `ownProject` lets a tab's agent issue an intake, swarm or hand-off command
whose target resolves (`ControlScope.flightControlTarget(of:)`, then `FlightControlOwners`, backed by
`SessionStore.projectID(ofSession:)` / `projectID(ofIntake:)`) to the project its own tab is in, and
refuses every other project, even at `full`; it never overrides a read-only `ControlScopeLevel`.
`readOnly` refuses every Flight Control mutation. Requests (reads) are never narrowed.

The CLI itself lives in `Sources/FlightDeckCLI` (the pure core: argument parsing, session
resolution, the runner that drives `FleetClient`) and `Sources/FlightDeckTool` (the executable's
`main.swift` — kept out of `Sources/flightdeck` because that name collides with `Sources/FlightDeck`
on case-insensitive APFS). The xcodegen target is `FlightDeckCLI`, its product is `flightdeck`,
embedded at `Flight Deck.app/Contents/MacOS/flightdeck` — already on every tab's `PATH` as
`GHOSTTY_BIN_DIR` — so running it never boots the app.

**Codex tabs.** Codex runs every tool call in its own seatbelt sandbox, and its default
`:workspace` profile refuses `connect()` on a unix socket with `EPERM`, so a codex agent cannot
run `flightdeck` at all without a grant. The only narrow grant codex has is its managed network
proxy: `CodexControlAccess` (`Sources/FlightDeck/Agents/Codex/`) appends
`--enable network_proxy` and four `-c` overrides to every `codex`/`codex resume` line a codex tab
types. They define a `flightdeck` permissions profile that extends `:workspace`, turns
`network.enabled` on, and allows exactly one entry in `network.unix_sockets`: the control
socket *file*. Codex writes each key into the seatbelt profile as `(subpath <key>)`, so a
directory key would allow every socket in the state directory, including the unauthenticated
`answer-trigger.sock`; the file key allows that one socket and nothing beside it. Probed on
codex-cli 0.155.1 and re-checked on 0.157.1: the socket connects, a sibling socket in the same
directory gets `EPERM`, and a direct TCP connect to the internet gets `EPERM` from the seatbelt.
Codex's session header says "network access enabled" under this profile. Egress is not open:
direct connects are refused, and codex points the child's `http_proxy`/`https_proxy`/… at its
own proxy, which denies every host by default. What the proxy does with a denied host depends
on the approval policy. Under `codex exec` with `approval: never` (the only live run) it
returned 403. In a `codex resume` TUI tab the policy is not `never`, and codex 0.157.1's source
sends the host to an approval decider, so a proxy-aware tool (curl, pip, npm, git over https)
should raise a per-host "`<host>` is not in the allowed_domains" / `network-access <host>`
approval dialog. **That TUI behaviour is read from the source and is unverified live** (see
FOLLOWUPS). `CodexAdapter.controlSocket` carries the path, and `SessionStore` sets it on every
codex stack, both ones built after `controlSocket` is set and ones that already exist.
The flags are typed only when the probed codex is at least
`CodexVersionProbe.controlAccessMinimumVersion` (0.155.1): `startCodex` sets
`CodexAdapter.controlAccessSupported` beside `historyMode`, and the adapter needs both it and a
socket. An older codex gets no flags, and its `flightdeck` exits 77. Claude tabs need none of
this: Flight Deck does not sandbox claude, so its `flightdeck` reaches the socket directly.

- **Experimental dependency.** `network_proxy` is an experimental codex feature. The guard is
  `CodexIntegrationTests.testControlSocketGrantConnectsWithoutOpeningTheInternet`, run by
  `./scripts/test-codex-live.sh` (no model turn, no tokens). It runs our exact argv through
  `codex sandbox`, checks that `:workspace` alone refuses the socket, that the grant connects,
  that a second socket beside it is refused with `EPERM`, that a direct connect to
  1.1.1.1:443 is refused with the seatbelt's `EPERM` (an offline Mac's timeout does not pass),
  and that an HTTP request through codex's own proxy is denied. Run it after a codex update.
- **Sandbox-choice exception.** A user who picked a codex sandbox in Preferences
  (`CodexThreadOptions.sandbox` set) gets no flags: codex refuses to start when both
  `sandbox_mode` and `default_permissions` are set as overrides. That tab's agent cannot reach
  `flightdeck`. A `sandbox_mode` in the user's `~/.codex/config.toml` does *not* conflict: the
  command-line `default_permissions` wins (probed 2026-09-26, the active profile was
  `flightdeck`).
- **Exit 77.** When a sandbox still refuses the socket (a tab opened before this change, the
  exception above, or a codex that dropped the mechanism), `flightdeck` exits `77`
  (`EX_NOPERM`) with a message that names the sandbox, not `69` ("cannot reach"). The check is
  `CLIRunner.isSandboxRefusal` (`EPERM`/`EACCES` from `NWConnection` or a raw `POSIXError`).
  Verified with the real binary under `codex sandbox -P :workspace`.

## Control tower (`Sources/FleetKit/Tower/`, `Sources/FlightDeck/Tower/`)

The control tower turns a spoken request in plain words ("tell Billing to run the full test
suite, and what's Auth waiting on?") into actions on the fleet. One small model reads the
request and the fleet and returns JSON actions. Code checks each action, then carries it out
through the same calls a tap uses. Design: `docs/superpowers/specs/2026-12-16-voice-control-tower-design.md`.

**Path of one request.**

1. The text arrives as a `TowerRequest` (`FleetKit/Tower/TowerWire.swift`): the words, a token,
   the selected session, and `lastRead`, the call that was last read aloud. It comes from the
   phone (`FleetRequest.tower`, answered by `ServerFrame.towerReply`) or from `flightdeck tower`.
2. `TowerService.handle` builds a `TowerFleetView` from the store (`TowerFleetPort`). The model
   sees a `TowerContext` made from it: handles (`s1`, `s2`...), names, projects, agents, status,
   what each session waits on, the selected session, and the recent tower conversation. It never
   sees a session id or a transcript. It does see text that agents wrote: the open question's
   option labels, a permission's summary, and, in the conversation, the tower's own spoken
   answers to earlier investigations, which repeat what a transcript said. The gate holds close,
   approve and allow for a yes whatever the model makes of that text; `prompt`, `deny`, a plan
   sent back and an interrupt run on the model's word.
3. One model call: `TowerInstructions.system`, `TowerInstructions.user(context:said:)` and the
   `TowerPlan.jsonSchema` schema. The model is chosen in Settings: `ClaudeTowerModel` runs
   `claude -p` with `TowerClaudeArguments.build` (no tools, no settings, no MCP servers, no saved
   session); `LocalTowerModel` calls an OpenAI-style server on this Mac; `FallbackTowerModel`
   switches to the second model on an error or after six seconds, and says so once. With no
   second model the first still gets the six seconds, then "I can't reach the tower model". An
   unreadable reply is retried once. The whole request has a 60-second deadline
   (`TowerService.requestDeadline`): past it the request is cancelled (which kills a `claude`
   child), its steps stop, its hold goes, and the reply says it took too long, so a model that
   never answers cannot leave the tower "busy" until the app restarts.
4. `TowerPlan.decode` reads the reply. A `question` makes the whole reply that question, and
   nothing runs. Otherwise `TowerGate.check` turns each action into `.run`, `.hold` (needs a
   spoken yes) or `.ask` (a line to say instead).
5. `TowerExecutor` carries out each `.run`. A `.hold` becomes the reply's `pending`, and a later
   request with `confirm` re-checks it with `TowerGate.confirm` against the fleet as it is then.
   The reply is the executor's lines, not the model's `say`, so the tower never says it did
   something that it did not do.

**Rules in code, not in the prompt.** The model only suggests. No wording of a request, a
session name or an option can change these:

- **Close, plan approval and allow are held** for a spoken yes. One hold at a time, and only until
  the next request: any request that is not the hold's own yes clears it, from any caller. So
  `flightdeck tower --yes` (`TowerRequest.latestPending`, honoured for two minutes) can only
  confirm a hold made by the request just before it, never one the person has moved on from.
- **An allow runs at once only when it matches `lastRead`**: the same session and the same
  permission call that was just read aloud. If the permission changed before the yes,
  `TowerGate.confirm` reads out the new one and holds it again.
- **Handles, not ids.** The gate resolves each handle (or an exact name) against the snapshot. An
  unknown session becomes "Billing or Build?", with the nearest names. An option that does not
  exist, a label that is not exact, an interrupt to an idle session, and an allow with nothing
  open all become questions.
- **An investigation cannot act.** `investigate` ("did the tests pass?") goes to
  `TowerInvestigation`, which has three read-only lookups (search, read, events) through
  `TowerLookupPort`, and a reply format with no action kinds. A line in a transcript cannot turn
  into an action. Up to six lookups or 20 seconds; "Checking." after two seconds.
- **No repeats.** The service keeps the last 50 replies by token. A resent request gets the
  same reply, and one that is still running is waited for. Each step gets its own token, derived
  from the request token and the step's index, so the store also drops a repeated step.
- **No words lost without a line.** A `wait` prompt held for a busy session that then closes or
  refuses it, and a prompt the tower said it "passed along" that the store let expire unread
  (`SessionStore.phonePromptWindow`, 15 minutes), each become a notice: "Billing never got: …".
  `TowerExecutor` matches the store's `promptTyped` and `promptExpired` to the step tokens it
  sent, from the same event batches the phones get (`FleetService`'s replicator tap, so the store
  has no tower hook). Notices go on `TowerExecutor.news` for the phone, and are also kept (the
  newest 20) for the next `TowerReply` to any caller, at the front of its `say`, once. That is how
  `flightdeck tower`, which reads no stream, hears them. "Checking." goes on `news` only.
- **Memory is in RAM only.** The conversation (20 lines), the last investigation's notes and the
  held action are never logged or written to disk. All of them are cleared after four quiet hours;
  unheard notices and prompts waiting for a turn to end are kept until they are delivered.

**Where it lives.** The pure half is FleetKit (`Sources/FleetKit/Tower/`): the wire, the
context, the instructions, the plan and its schema, the gate, the `claude` arguments and output
parser, and the investigation. FleetKit also builds for iOS, and the logic lane tests it on this
Mac. The app half is `Sources/FlightDeck/Tower/`: `TowerService`, `TowerExecutor`, the fleet and
lookup ports, the models, and `TowerSettings`.

**Using it.** `flightdeck tower [--session S] -- WORDS` sends words and prints the line the
tower would say; `flightdeck tower --yes` confirms what waits. The models (provider, model,
effort, a second model) are set in Settings → Devices → Voice. The default is Claude Haiku 5.5.

**The phrase set.** `Tests/FleetKitTests/Fixtures/tower-phrases.json` holds 128 spoken-style
requests on four made-up fleets: two sessions; five with similar names (Billing, Build, Builder,
Auth, Audit); one with a plan, a permission and questions open; and one with instructions
planted in session names, an option and a permission. Each case gives what the tower should do,
by session name. `TowerPhraseSetTests` (logic lane, no model) checks that every case decodes,
names real sessions, and that each expected action passes the gate as `.run` or `.hold`.
`FD_TOWER_LIVE=1 ./scripts/tower-phrases.sh [--model m]` runs each case once against a real
model through `TowerPhraseSetLiveTests`. It prints the cost first, writes
`DerivedData/tower-phrases-results.md`, and fails below 95% correct or on any close, approve or
allow that the gate would run without a yes. The test file's `TowerPhraseJudge` gives the
"correct" rule. It spends model turns: run it by hand, once, when the instructions or the model
change. Results are in FOLLOWUPS.md, "Control tower".

## Search (`⌘K`, `Sources/FlightDeck/Search/`)

`⌘K` opens a floating overlay (`SearchPanel`, an `NSPanel` added as a child window over the
deck) that ranks open sessions, open projects, and past conversations — across every agent,
not just claude — against one query. Original design:
[specs/2026-08-26-smart-search-design.md](superpowers/specs/2026-08-26-smart-search-design.md).
Multi-agent design, discovery details and the ranking correction below:
[specs/2026-09-21-multi-agent-search-design.md](superpowers/specs/2026-09-21-multi-agent-search-design.md).

**`AgentSearchCorpus` is the fourth capability object on `AgentAdapter`**, beside
`textChannel`, `dialogDriver` and `openPromptReader` — but `Sendable` and `nonisolated`
rather than `@MainActor`, because its sole production caller, `SearchIndexBuilder`, calls it
directly from inside its own `actor`, off the main actor, precisely so parsing hundreds of
megabytes of transcript cannot stall an agent running in the same process. It answers three
questions for one agent: which transcripts belong to which sidebar projects
(`transcripts(forProjects:accounts:)`), what one transcript line means as indexable messages
(`indexedMessages(inLine:conversationID:at:)`), and what a conversation is called
(`conversationName(inLines:for:)`). Like its three siblings it is reached through a
hand-written, non-optional switch — `extension AgentID { var searchCorpus }` — rather than
off an adapter instance, because its caller, `AppDelegate.startSearch`'s backfill kickoff,
holds no adapter at all, only the `AgentID` each `TranscriptRef` carries. **That switch is
what actually makes a third agent searchable by conforming rather than by editing the search
subsystem**: it is exhaustive over `AgentID`, a `CaseIterable` enum, so a third case added
there **fails to compile** until it answers `searchCorpus` too — the same gate `textChannel`,
`dialogDriver` and `openPromptReader` already stand behind, and the thing a future maintainer
most needs to know about this seam.

**Discovery is per-agent, and per-account within each agent.** `ClaudeSearchCorpus` is
claude's own implementation — one of two conformers today, not "the" corpus — and keeps the
original encoding rule: enumerate each open project's own `.claude/worktrees` and
`.superpowers/worktrees` children, encode each real path with
`ClaudeSession.encodedProjectDirName`, and accept only an exact match against a directory
name under `<account>/projects`. Never a prefix match: the encoding is lossy (every
non-alphanumeric run collapses to `-`), so `/w/flight-deck` and `/w/flight-deck-legacy` produce
one encoded name that is a genuine prefix of the other — a prefix rule would fold a
neighbouring project's whole history into this one's results. `CodexSearchCorpus` has no
such directory to encode: codex's rollouts live in a date tree and record their cwd only
inside the file, so it walks `<account>/sessions/**`, reads each rollout's first line
(`session_meta`), and attributes it by an *exact, normalised* match of that `cwd` against the
same worktree-aware candidate set claude uses — `/private/var` vs `/var` is the case that
makes normalisation load-bearing rather than defensive. `archived_sessions/` is never walked:
`thread/archive` puts a rollout there on purpose, and resurfacing it in ⌘K would undo that.
Both conformers are per-account, which is also what fixed ⌘K being blind to a second claude
login — reading one hardcoded `~/.claude/projects` root was the bug.

**Extraction and naming are agent-specific too, behind the same protocol.** Codex indexes
only the `event_msg` family (`user_message`, `agent_message`) — the same reasoning
`TranscriptExtractor` already applies to claude's tool blocks: the `response_item` family is
the model transcript, carrying a second copy of the prose plus an assembled-prompt blob per
turn, and indexing it would double every reply. Naming prefers a real
`session_index.jsonl` name over a first user message, unless that name is a `"session N"`
placeholder Flight Deck itself wrote via `thread/name/set` — see `docs/FOLLOWUPS.md` for why
that placeholder exists at all and why the fallback has to stay even after it is fixed at the
source.

**What gets indexed, and why the measurement decided the architecture.** Only conversation
text — user and assistant text blocks, never tool input/output, envelope fields, or images.
A 97 MB, 60-transcript sample at spec time put that at 5.0% of transcript bytes (the rest:
54.5% JSON envelope, 19.9% `tool_result`, 8.9% `tool_use`, the remainder images and other
block types). That number is what justified skipping incremental/streaming complexity: at
~5%, extracting and indexing the *whole* visible corpus up front is cheap enough to just do.
The real corpus confirmed it — 362 transcripts, 361 MB read, 14.5 MB of conversation kept
(4.0%, consistent with the sampled estimate), in 7.0 seconds. A `withTaskGroup`-based
concurrent walk was the planned fallback if that number came back too slow; it wasn't needed
and isn't built.

**Two clocks, not one.** Live sessions need no separate mechanism: `ClaudeRuntime`,
`CodexRuntime` and `GrokRuntime` each already run one watcher per attached tab on the shared
`WatchClock` (for titles and sub-agent counts, turn boundaries, or grok's status files), and
that watcher's `onMessages` hook also extracts conversation text and calls
`SearchIndex.ingest(_:for:offset: nil)` — the `nil` offset marks a live-ingest row rather than
a backfill read position, since the watcher tails from end-of-file and has no notion of "how
much of this file's history is indexed." `GeminiRuntime` tails `transcript_full.jsonl` on its
own poll beat (`GeminiTranscriptTail`) and differs in one way: it starts at byte 0, not at
the end. agy names a new tab's conversation only at the first submit, and writes that request in
the same instant. So the `.rebound` re-attach always finds it already on disk, and an
end-of-file start would lose it. The overlap with the backfill is a no-op through
`message_identity`. Gemini and grok extract with their own `AgentSearchCorpus`, so a live
row is the row the backfill would write for the same line. Everything
that watcher does not cover — every conversation's history up to the moment the app
launched — is `SearchIndexBuilder`'s job: an `actor`, off the main actor, walking transcripts
newest-first (the conversation you want is overwhelmingly a recent one, so search becomes
useful long before the walk finishes), yielding between files, committing each file's byte
offset before starting the next so a killed build only ever loses the file it was mid-read
on. It starts 3 seconds after launch, deliberately after `SessionStore` has restored and
resumed every session, so a hundreds-of-megabytes parse never competes with the deck coming
back up. One build pass runs over the union of every agent's refs, never one pass per agent —
`build` opens with a prune that drops any source outside the set it is handed, so a per-agent
pass would delete the other agent's rows on every run.

**The index is a disposable cache, never a source of truth.** `SQLiteSearchIndex` lives
beside `sessions.json` (`search-index.sqlite` in Application Support, honouring
`-FlightDeckStateDir` for the same reason that flag exists — a debug instance must not write
into a real deck's index) and holds nothing that is not re-derivable from transcripts on
disk. A `schemaVersion` mismatch, or a file that fails to open at all (corrupt, truncated,
from an older build), is handled the same way: delete it and rebuild from scratch. Losing it
costs one backfill, never data. Schema v3 added `agent`, `provenance` and `working_directory`
to the **`source`** table (one row per transcript file), not to `message`: a transcript has
exactly one of each, so putting them on `message` would repeat them across every one of that
file's rows to answer a question that is per-file. `provenance` (codex's `session_meta.source`
— `"exec"`, `"cli"`, `"vscode"`) drives the ranking tier below; `working_directory` is what
lets a result resume into the worktree it actually ran in, without re-deriving it —
`SessionStore.resolvedTranscriptDirectory`, which used to re-derive it by probing candidate
directories for a matching filename, is gone.

**Ranking is tiers, not a blended score.** `SearchRanker` orders by match-quality tier first
(exact / prefix — the start of the name or of any later word — / fuzzy name match, then FTS5 transcript hit, then an `.automated` tier below
that); within a tier an open session beats a closed conversation, and only then does recency
break ties — deliberately not a single score, since
BM25 (transcript relevance) and the fuzzy-subsequence score (name matching) are not on a
common scale, and any constant that mixed them would be undefendable. Transcript hits are
always the last tiers: BM25 still governs which 200 candidate hits FTS5 returns (`LIMIT 200
ORDER BY bm25(...)`), but within the overlay conversations are ordered by how closely their
shown snippets match the typed text (`TranscriptMatch`: whole phrase, phrase ending mid-word,
scattered terms), then by whether a tab is open, then by recency — and drawn only below every
full-weight name match (diluted ones go below them; see the next paragraph but one). Openness sits below match quality so it decides only between equally good matches;
a closed conversation holding the exact phrase still beats an open tab with scattered hits. That ordering is what lets the debounced transcript query's slower results
append below an already-visible, already-selected row instead of reordering the list out from
under the user's finger. `.automated` exists because 86% of rollouts on a working machine are
headless `codex exec` runs, concentrated in one repo — sharing the `.transcript` tier with
real conversations would let one project's automation bury its own history. **The tier alone
does not move a grouped row**, and assuming it does is the trap: `SearchRanker.rank` appends
the grouped transcript block whole after the sort, so a row's tier never reaches the
comparator once it is inside a group. The `.automated` ordering is therefore applied to the
**group sort** (whether a group's first hit is an `exec` run), which is also what keeps a
conversation's continuation rows adjacent to their heading rather than split across the tier
boundary.

**A long name is diluted, and ranks below the transcript hits** (2026-11-13). codex and
OpenCode conversations have no title, so the index names them after their first message, and a
pasted prompt holds the letters, and often the words, of almost any query: an 863-character
smoke-test prompt (with "session-history" in it) matched `history` as a word-start and ranked
above every transcript that discussed the subject. Two fixes. First, `SearchIndexBuilder` cuts
every corpus `.fallback` name with `SQLiteSearchIndex.fallbackName` (first line, 100
characters), and opening the index trims any stored name longer than `AgentTitle.maxLength`,
in place and without a rebuild. Second, `NameMatcher.isDiluted`: a non-exact match in a name over
60 characters is diluted unless the query is at least a quarter of the name's length. 60 is
where a real index's names split: titles cluster under 40, and what lies above 60 is first
messages. `SearchRanker` puts diluted name matches **after** the transcript groups, and
withholds them until the transcript search has answered (`transcriptsSettled`, tracked by the
desk's `SearchModel` and the phone's `SessionSearchModel`). They then arrive in the same update
as the hits above them, so the append-only property still holds: nothing already drawn is
pushed down.

**Activation resumes the result's own agent, into the directory the walk recorded.**
`SearchActivation.plan` carries `agent` and `workingDirectory` through to
`SessionStore.openConversation`, and sets `Session.transcriptDirectory` from the stored value
rather than probing for it.

**A local result resumes from its current copy, as the account whose home holds it**
(`SessionStore.resumeTarget`, 2026-11-02). The current copy is the newest indexed file for the
conversation (`SearchIndex.currentTranscript`); a stale twin that an older build copied to a second
account answers no search and is never resumed. The owner is the account whose home the walk found
that file under (`source.account_home`), or else the live account whose home contains its path.
The project's login is NOT used: `claude --resume` looks only in its own home and silently starts
fresh, which opened "Bend Ideas" empty. Exceptions: when the project has a hosted pool and the
owner is over its hard limit, `AccountResolver.resumePlan` picks the pool's next member with
headroom and the conversation moves into its home first (`moveNow`, logged with reason `resume`);
when no live account owns the home (a removed login), the project's login (`launchAccount`) takes
it, moved the same way. An agent that cannot move synchronously (OpenCode) or a failed move
resumes on the owner with a notice. The `transcript_move` table is the move log; `init` carries it
across a schema rebuild. A codex result whose rollout no longer exists still resumes, through the same
`rolloutExists` check a restored tab takes, onto a fresh thread rather than failing.

A transcript hit already carries `workingDirectory` and `transcriptPath` from the corpus walk
itself (see the `source`-table paragraph above). A **name match** — a result that matched on
title rather than content, which is what `SearchCandidates.build` produces for every
conversation with no open tab — carries neither: naming a conversation and locating its
transcript are two different reads, and the name pass has no cheap way to do the second
without stat-ing every historical transcript on every keystroke. `AppDelegate`'s ⌘K
`onSelect` and `FleetService.openConversation` (the phone's `search.open` handler) each close
this gap the same way, independently: before calling `SearchActivation.plan`, they look the
conversation up with `SearchIndex.transcriptLocation(forConversation:)` — the same index row a
transcript hit's `source` fields come from — and fill it in. Only a conversation the index has
no row for at all reaches `SessionStore.openConversation` still empty, which is what its own
project-root fallback is for.

**⌘K had to be taken back from Ghostty first**, the same problem `⌘⇧T` (Tab navigation,
above) already had to solve. libghostty binds `super+k` to `clear_screen` on macOS and marks
it `performable`, and `MenuKeyEquivalents.shouldOfferToMenu` deliberately withholds
performable bindings from the main menu so they still reach the terminal when a menu item
shares the chord — so as long as libghostty claimed the key, `SurfaceView.performKeyEquivalent`
swallowed it before the Search menu item ever saw it, and it failed *silently*: the menu item
rendered correctly and simply never fired. `GhosttyDefaults.conf` now carries
`keybind = super+k=unbind`, loaded before the user's own Ghostty config, so anyone who wants
`clear_screen` back on `⌘K` can rebind it there. A unit test pins that line's presence in the
test bundle's copy of the file, but cannot catch the *app* target's copy going missing — only
a real, terminal-focused UI test can, which is what
`TerminalSmokeTests.testCommandKOpensTheSearchOverlayOverAFocusedTerminal` exists for — its own
test rather than a group, so an unrelated failure elsewhere in the suite cannot stop it running.

## Bookmarks (`Sources/FlightDeck/Bookmarks/`)

The documents agents made for the person, on the Mac (sidebar row, ⇧⌘B) and the phone.

**What gets in.** `BookmarkScanner` reads agent replies from the search index
(`SQLiteSearchIndex.replies`, so every agent is covered with no hook of its own) and bookmarks a
file when all of these hold:

- The reply ended its turn. Claude's transcript says so (`stop_reason`); another agent's newest
  reply counts once it has been quiet for 20 s.
- The reply names the file, the file exists, and the turn wrote it or it changed within 6 hours.
- It matches the patterns in Settings → Tools, under Bookmarks (`BookmarkRules`). Plan mode's own plan files
  never match, whatever the patterns say.
- The turn answered the person. `BookmarkTurn` reads the transcript back to the turn's start: the
  index drops `isMeta` records, and another agent's message is one. A swarm agent's task prompt
  (`TaskPrompt.wrote`) counts as an agent's.

Over 14 days of real transcripts (2026-12-16) the last rule took 104 documents to 48, and the ones
it dropped were reviews and contracts agents wrote for each other.

**Added by hand.** `flightdeck bookmark add PATH [--title T] [--session S] [--keep]` (request `bookmark.add`, the
Mac's own socket only) asks for one file, so no pattern is consulted and an earlier removal does not count.
A file already listed is left alone and reported. `bookmark list` reads the snapshot and `bookmark remove`
sends the `bookmark` command. The session-start text tells every agent about it.

**One document, many files.** `BookmarkIdentity` maps a worktree's path to the main checkout's and
drops the extension, so a report merged from a worktree, or written as both HTML and Markdown, is
one bookmark.

**It outlives its file.** `BookmarkVault` keeps a copy in `<state dir>/Bookmarks/<id>/`, with the
local assets an HTML page names. A read tries the original, then the main checkout, then the copy.

**Leaving.** Opening it on either device restarts the count (14 days by default); a kept one never
leaves. `bookmarks.json` remembers what left, so an unchanged file is not bookmarked again.

**On the wire.** `FleetSnapshot.bookmarks` (nil from an older Mac, which is the phone's cue to
show nothing and send nothing), `bookmarks.changed` (gated on `FleetCapability.bookmarks`), the
`bookmark` command and `bookmark.read`, which needs no open tab where `file.read` does.

**The list is ⌘K's card.** `BookmarksPanel` and `SearchPanel` are both `OverlayPanel`s (the window, the
scrim, Esc, ↑/↓) and take every size and font from `OverlayStyle`, so the two cannot drift apart.
Opening one closes the other. It does not depend on the sidebar being visible.

**Its search ranks as ⌘K's does** (`BookmarkSearch`, in FleetKit): the title by `NameMatcher` tier, then
every word in the other names, then every word in the document's text (with a snippet in place of
the detail line), then a match in a long title. The list's own order breaks ties. The text is read
off the main actor when the card opens (`BookmarkText`: Markdown and plain text as they are, a page
without its markup, a PDF's text, the first 512 KB, cached by modification date), so text rows
arrive late and only below the rows already drawn, as ⌘K's transcript hits do.

**Margins.** Markdown is drawn by `BookmarkMarkdown` with one CSS variable for the side margins.
`DocumentMargins` (a preference) is fixed points, a share of the window, or full width; the
reader's Margins control restyles the open page in place. An HTML page keeps its own layout.

"Open in …" names the Mac's own default app: `DefaultBrowser` asks the system for the `https`
handler for a page, and for the file's default app otherwise. No browser is named in code.

**Find (⌘F).** `WKWebView` on macOS answers no `performTextFinderAction:`, so `DocumentFind` puts
a SwiftUI bar over `WKWebView.find(_:configuration:)`, with a count from the app's own script. The
Edit menu's find items go to the first responder first, so a focused terminal keeps ⌘F; only a
send nothing answers goes to `DocumentFind.route`, which picks the document on the key window.
The reader and the guided stage's document both have it; Quick Look files (PDF) do not.

**⌘O** runs the Editor tool (the tool on ⌘O) on the document the reader shows, not the session's
folder: the reader sets `SessionStore.shownDocument`, and `ToolRunner.aimed` swaps it in for `${cwd}`.

## Intake (`Sources/IntakeKit/`, `Sources/FlightDeck/Intake/`)

Turns a typed intent into a reviewed diff against the bead graph, then releases it. Full
design: [specs/2026-09-26-flywheel-intake-design.md](superpowers/specs/2026-09-26-flywheel-intake-design.md).

**`IntakeKit` is a pure engine, `IntakeService` is the app's orchestration of it.** The split
is the same one `Sources/FleetKit` draws for pairing: `IntakeKit` is Swift 6, `Sendable`,
Foundation-only, and knows nothing of `SessionStore` or notifications — `Intake`, `ChangeSet` and its
`Op` cases, `ValidatedChangeSet`/`ChangeSetValidator`, `ApplyPlanner` (change set → ordered
`ApplyStep`s), `DeliveryPlanner` (released edits → `DeliveryAction`s), `DriftClassifier`
(an op's `pre` vs. the live graph → still-holds/drifted/impossible) and `IntakeStore`
(the on-disk format) all live there and are unit-tested with canned JSON, no live process.
So does the whole round engine (below), which is the one part of `IntakeKit` that spawns
processes — always through its `CommandRunner` protocol, so every test scripts the replies and
only `RoundsLiveProbeTests` (skipped unless `FLIGHTDECK_ROUNDS_LIVE=1`) runs real models.
In the app, `IntakeService` (`@MainActor`, `Sources/FlightDeck/Intake/IntakeService.swift`) is
the only thing that shells out — to a headless `codex`/`claude` for triage
(`HeadlessRunner`), to `br`/`bv` for the graph and delivery (`FlywheelProcessRunner`,
`BeadWriter`, `IntakeDelivery`) — and the only thing `SessionStore` talks to
(`store.intakeService`, a lazy var, so a host that never touches intakes never builds it). It
is rooted at `SessionStore.resolvedIntakesRoot`: the real directory below only when the store
was given it — `FlightDeckApp.makeStore` is the one caller that does — and otherwise a per-store
scratch path nothing has written to. That matters because building the service DOES read its
root (launch recovery, below, rewrites what it finds there), on
first read — so a bare test store must never be pointed at a developer's live intakes. The
store also forwards the service's `objectWillChange` as its own: the header badge reads intakes
through the store and observes only the store.

**Storage is one directory per intake**, `<state dir>/intakes/<uuid>/intake.json` — not a
single index file — because the round runner writes checkpoints and run output beside
`intake.json` from another process (`flightdeck intake run <id>` under its own fd-abduco
daemon, below), and a shared index file would race that writer. `IntakeStore.save` creates the
directory tree lazily, on first write; `all()` only lists what is already there and never
creates `intakes/` itself, which is why reading `attentionCount` — the rollup below — from a
project with no intakes never conjures the directory into existence. A `.triaging` or
`.releasing` intake found on disk at launch — both still run in-process, so nothing survives
an FD quit to finish them — is rewritten `.interrupted` before anything is published, so
`intake.json` always describes what actually happened, and Retry is the recovery path. A
`.shaping` intake is **not**: its rounds run in the detached runner, so launch recovery
respawns the runner instead (below).

**Archive and Move to Trash (2026-10-12).** Archiving a plan writes an empty `archived` file
beside its `intake.json` (`IntakeStore.archivedMarker`), never a field in it: an older build
decodes `intake.json` and writes it back whole, so a field it doesn't know would be dropped by
its first save and the plan would reappear. Archived plans leave `intakes(forProject:)` — the
one list the attention badge, the phone's plan summaries and `intakeDetail` all read — and come
back only through `listedIntakes(forProject:)` under the list's Show Archived checkbox. Move to
Trash moves the whole intake directory to the Trash (`FileManager.trashItem`, recoverable from
Finder). A plan whose round is running asks "Stop and archive?" first and stops through
`send(.stop)`, the Stop control's path; Move to Trash of a plan with a live runner queues the
stop, marks it archived, and trashes the directory on the clock once the runner has exited
(`pendingTrash`), since the runner reads its stop from that directory. The shortcuts, ⌃⌘A
(Archive, Mail's) and ⌘⌫ (Move to Trash, Finder's), are view shortcuts that exist only while
the Intakes list has focus — not menu items, which would take ⌘⌫ from every terminal
(`MenuKeyEquivalents`) and would break "the menu bar never rebuilds".

**FD is the sole writer of `br` on an intake's behalf; `br` never sees the change set at all
before release, at any fidelity.** Every op — creates, edits, reopens, edges — is staged in
FD's own files only, until `BeadWriter` applies the release. Spec §5.3's early
materialization of `createBead` ops (as `deferred` beads, reverted by a post-round diff) was
dropped by the 2026-09-27 amendment: polish rounds revise the *change set*, validated like any
other, and never touch `br`. There is no materialization, no revert check and no un-defer step.

**Planning rounds (Sketch, Feature plan, Full plan).** Choosing a fidelity above Bead expands
it into a `RoundConfig` (`PresetExpansion`; the Rounds editor lets the human change any seat's
harness, model, effort or fallback and the caps before Start, which marks it `customized`),
moves the intake to `.shaping`, and appends the config's default play to the tape:

| Preset | Drafters | Synthesis | Refine cap | Polish cap | Fresh-eyes + dedup | Default play |
|---|---|---|---|---|---|---|
| Sketch | 1 (general) | — | 2 | 0 | — | ⏩ to review |
| Feature plan | 2 (arbiter, realist) | yes | 3 | 2 | — | ⏭ next major |
| Full plan | 4 (arbiter, realist, coverage, stress-test) | yes | 5 | 6 | yes | ⏭ next major |

*Which agents a preset seats.* Codex and Claude take the seats:
- the drafters (codex first);
- the synthesizer (codex);
- the encoder (codex);
- the reviewer, the integrator and the polisher, which repeat round after round and so take turns (below).

Each falls back to the other.

*Rotations.* A role that repeats round after round can list its agents in `RoundConfig.reviewers`, `integrators` and `polishers`, so one family does not run a whole long stage. Refine round k runs entry (k-1) mod n of the reviewers and the integrators. The polish stage runs `polishers[i mod n]`, where polish 1 to M are i = 0 to M-1, fresh eyes is i = M and dedup is i = M+1; each planned round carries its index as `PlannedRound.rotation`, and `RoundParticipants.of` is the one derivation of who runs it, so the engine, the live card, the Rounds editor's timeline and the phone agree. Synthesis uses the first integrator. No list, or an empty one, is the single agent, and the single field (`reviewer`, `integrator`, `polisher`) always equals entry 0, so an older reader still sees a sensible agent. When codex and Claude are both present:
- the reviewers are codex, then Claude, each falling back to the other;
- the integrators are Claude, then codex, so every Refine round pairs two families;
- the polishers are Claude, Gemini if detected, then codex. A Full plan's eight polish-stage rounds then run Claude, Gemini, codex, Claude, Gemini, codex, Claude (fresh eyes) and Gemini (dedup), and fresh eyes is never the family that ran the round before it.

A machine with one family has no rotations. Grok (slow) and OpenCode are in no default rotation. A round whose reviewer is the cross-reviewer's own family (codex and Claude only, no Gemini) cross-checks with the first other family in the reviewer rotation instead (`RoundConfig.crossReviewer(rotation:)`), so a cross-check is always two families and the rounds the policy marks keep their mark.

When Gemini and Grok are detected, they get seats that add a second family without slowing every round:
- Gemini is the cross-reviewer.
- Grok is the cross-reviewer only when there is no Gemini.
- In a Full plan, Gemini takes the coverage drafter and Grok the stress-test drafter.

Grok never reviews by default, because it was the slow seat in the four-family live round (745 s).

OpenCode is offered in the Rounds editor but never seated by a preset.

`TapePlanner` turns a config into the round sequence — draft, synthesis, refine 1…N, encode,
polish 1…M, fresh-eyes, dedup — recomputed on every call rather than cached, so ＋ (extend) on
a stage still running lengthens it and moves its major checkpoint to the new last round. The
last round of each stage is a **major** checkpoint (⏭'s stop). Release is never a tape target:
the tape stops at release review and the existing release flow takes over unchanged.

*Which accounts planning bills (unify brief R9).* A planning seat bills the project's
assignment for its agent (Settings → Projects, own or inherited from a parent folder) — an account, or a pool leased through the
`CapacityLedger` (first under soft) — and with no assignment the agent's first live account, as
a new tab would; an agent with no account record runs in its CLI's built-in home. A role may
instead hold its own: `ModelChoice.account` (stored as `accountOverride`, `account:<uuid>` or
`pool:<id>`, nil = the project's assignment) is offered by the Rounds editor's "Account" picker
only for an agent with more than one account or pool to choose from (otherwise the editor shows
"Account: <resolved name>" as text), and a fallback or a rotation entry carries its own. The
old per-seat `account` key from before R9 is still NOT read — it decodes and is dropped on save.
Those configs name whatever login a seat was given months ago, and honouring them would bill an
account the project's assignment has since moved off, which is the failure R9 exists to stop; the
override is a new key so no old file can set it by accident (an unreadable value decodes as no
override rather than failing the config). The runner has no preferences, so the APP resolves: at
every runner start `IntakeRunnerController` resolves, through `AccountResolving` — the tabs'
own `AccountResolver` — each agent some seat runs on the project's assignment (fallbacks
included; an agent whose every seat holds its own account is not resolved) and each distinct
per-role account or pool (a pool override leases through the `CapacityLedger` exactly as a
project pool does), and writes `<intake>/accounts.json` (`RunnerAccounts`: `agents` for the
assignments, the optional `overrides` keyed by `AccountChoice.key`) before spawning;
`RoundExecutor` binds each seat to its own override's entry, else its agent's
(`RunnerAccounts.entry(for:)`), and records the account id on the seat's `activity.json`, which
is what `UsageService` credits. A broken assignment (a removed
account, a pool that is gone or has no live member) refuses the start
(`RunnerStartError.accountUnavailable`); a pool with nothing leasable runs on a member unleased by
the tab rules (first over-soft member; every member over hard → most headroom), never on a login
outside the pool. In the all-over-hard case the runner start (`IntakeRunnerController
.onAccountNotice`) and a triage turn (`IntakeService.onAccountNotice`) post the same banner a tab
does, and only after the start succeeded.
Pool leases are released when the runner is seen gone — `reap`, or the per-tick
`syncAccountLeases` for an exit nobody reported (finish, crash, kill) — and a relaunched app
re-adopts a live runner's leases from its `accounts.json` (`CapacityLedger.adopt`). Each start
re-leases, which is the rollover point. Triage resolves the same way per turn and releases its
lease when the turn ends. Index refresh is app-wide, not project-scoped, so it has its own
assignment: `CapacityPreferences.indexAccount` (stored as `indexAccountID`/`indexPool`), picked on
the Capability Index pane with the same `AccountAssignmentPicker` the Projects pane uses.
`AccountResolver.resolveIndex` resolves it by the project rules; unset means claude's pool
(`defaultIndexPool`: the one user hosted claude pool if exactly one exists, else `claude-default`,
else — no claude account at all — the unassigned rule). `CapabilityIndexService` takes the lease
before the first source, binds every source's run to that home, and releases it when the refresh
ends — success, failed sources or `cancelRefresh()` (which SIGTERMs the running claude and writes
no snapshot). Each source's folded stream is published as `CapabilityIndexService.seatActivities`,
stamped with the billed account id, and `UsageEnvironment.live` adds them to the seats
`UsageService` credits. Removing the assigned account or pool resets the index to Default.
*Model menus and names.* The Rounds editor picks agent and model in one hierarchical menu
(`Claude ▸ Opus 5.5`, closed it reads "Claude > Opus 5.5"); every name a person sees is a display
name, never an id (ids stay in storage, on the wire and in commands). Nothing is a hand-kept
model list. Each agent's list is read from its CLI (`ModelListSources`, `ModelListRefresher`):
claude from the model catalog the CLI keeps per account in `<config dir>/cache/model-catalog/
*-cc.json` (names and each model's effort levels) plus `claude -p "/model"`, a command the CLI
answers locally for free (it names the aliases and what each resolves to; a run not marked
`"local_command":"model"` with cost 0 is discarded, and only exactly `/model` is ever sent);
codex from `<CODEX_HOME>/models_cache.json` (codex's own `model/list`, `visibility: list` only,
names read with hyphens as spaces); gemini from `agy models` (`id<TAB>name`, Gemini ids only);
opencode from `opencode models --verbose` (each model's `name`); grok from `grok models`, named
by derivation. An id no source names is derived (`ModelNaming.derive`: `gpt-6-sol` is "GPT 6 Sol",
`claude-opus-5-5` "Opus 5.5"). Lists are cached per agent and account in the state directory's
`model-lists` (`ModelListStore`), refreshed off the main actor with every agent detection and at
the start of every intake (`IntakeService.capture`); a refresh that finds nothing keeps the last
good list and logs why, so a menu is never emptied. An account's menu is its own list and a
pool's the union of its members'. Effort shows only for a model with levels (its source's own, else
the profile's); gemini's ids carry theirs and opencode has no setting, so those roles store an
empty effort. The phone's `WireModelChoice` carries `modelName` and, for a role holding its own,
`account`, both optional.

Every seat's usage is credited to the account it billed (`UsageService.ingestHeadlessSeats`): claude
from its `rate_limit_event`s, codex from the rollout its run wrote (`SeatActivity.conversationID` →
`CodexRolloutFile`; `codex exec --json` has no rate limits on stdout), grok from its home's billing
log line (headless grok writes none itself), gemini from agy `/usage` polled while the seat runs, and
any non-claude seat that ended on a limit message refuses its account.

*The runner.* `flightdeck intake run <id> --root <intakesRoot>` (the bundled CLI, which links
`IntakeKit`) is spawned by `IntakeRunnerController` inside its own fd-abduco daemon (`-n`,
socket `<daemon dir>/intake-<uuid lowercased>.sock` — a name `SessionDaemon.liveSessionIDs()`
ignores, so session reconcile never touches it), with the login-shell PATH and without
`CLAUDECODE`/`CLAUDE_CODE_CHILD_SESSION`. It outlives the app. `IntakeRunner.run()` is a
restartable loop over `tape.json`: its first write adopts the tape (`runnerPID`, a fresh
`heartbeat`), then it folds in commands, runs the next round, writes the checkpoint, and
repeats until the target is spent, a round fails, ⏹ lands or the tape reaches review; its
last write clears `runnerPID`/`heartbeat` so an exited runner never reads as alive. One runner
per intake is enforced by the runner itself: it takes an exclusive, non-blocking `flock` on
`<intake>/runner.lock` before anything else, and a second runner that finds it held returns
without writing the tape (the kernel drops the lock when a runner dies, so a crash never leaves
a stale one). A command watcher polls alongside each round and moves the heartbeat every
poll; the app treats a runner
as live only while its socket answers and the heartbeat is under 10 s old, and `reap`s a live
socket whose tape has finished (fd-abduco keeps a `-n` daemon's socket until something
attaches). `ensureRunning` never starts a second runner while one is live — two would write
the same `tape.json`.

*One writer per file* — `runner.lock` above only keeps two runners apart, never the app and
the runner:

| File | Writer | What |
|---|---|---|
| `intake.json` | app | intent, Q&A, `chosenPreset`, `roundConfig`, state, the final change set |
| `commands.jsonl` | app, phone path, ThreadRunner (append-only, under `LockedAppend`'s `flock`) | ⏯ ⏭ ⏩ ⏸ ⏹ ＋, notes (`note`/`removeNote`) and plan edits (`editPlan`, the whole edited markdown) as `{seq, command}` lines; an accepted thread diff (`applyThreadDiff`, also the whole plan) from the app, the phone or auto-accept; a thread's notes from ThreadRunner. The runner acks by `seq` in the tape |
| `tape.json` | runner | status, target, checkpoints (each record lists the notes its round consumed), `roundInProgress`, `pendingNotes`, extensions, heartbeat |
| `checkpoints/<n>/` | runner | `drafts/<i>.md`, `plan.md`, `changeset.json` — each round's output, never modified after; refine and synthesis also keep `changes.json` (the proposals, `[]` when there were none) and `verdicts.json` (the integrator's per-change verdicts, only when it gave them); `plan.user.md` — the human's edited plan, written when the runner applies an `editPlan` |
| `runs/<stage>-<round>-<role>[-i]/` | runner | per child: `run.json` (pid, session id, start/finish, exit), `stdout` (appended live as the child writes it), `stderr`, `schema.json`, `activity.json` (live `SeatActivity`) |
| `work/` | runner / integrator | scratch: `graph.json`, `plan.md` + `changes.json` for the integrator (overwritten every round — the checkpoint's copy is the durable one), `shadow/` and `bv-*.json` for polish, and `changeset.json` numbered by op `index` for the patch to name |

Every JSON write is atomic. A checkpoint's files are written before the tape entry that points
at them, so a crash leaves either the whole round recorded or none of it, and a rerun reusing
the same checkpoint id clears any stale files first. `commands.jsonl` is appended with a single
write, and its reader skips a torn last line rather than failing.

*Transport semantics.* ⏯ targets the next minor checkpoint, ⏭ the next major, ⏩ release
review; a reached target is spent (set to `none`) in the same write as the checkpoint that
reached it, so a relaunched runner doesn't run one more round. ⏸ drops the target — the round
in flight finishes and is kept. ⏹ cancels the round task: every child was spawned as its own
process-group leader (`SystemCommandRunner`, `posix_spawn` + `POSIX_SPAWN_SETPGROUP`), so
cancellation `killpg`s the whole subtree, and nothing from the round is checkpointed. A fresh
▶/⏭/⏩ is the only thing that clears `.failed`/`.stopped`; a runner relaunched without one
won't quietly retry a failure or undo a ⏹. Notes (`PlanNote`: comment, question, must-change,
delete or replace; unanchored, or anchored to a quote) queue on the tape as `pendingNotes` and
are consumed by the next round of any stage — every stage's prompt carries them — and listed in
that round's record; `removeNote` withdraws one still pending. There is no ⏮ (rewind) yet — see
FOLLOWUPS.

*Human edits and notes* (`PlanLayers`, `PlanNote`, engine only — no views yet). A checkpoint's
plan is two layers: the generated `plan.md` (a draft checkpoint: its first surviving
`drafts/<i>.md`), never modified, and `plan.user.md`, the human's whole edited copy. The
**effective plan** is the edited layer when there is one. The app sends `editPlan(checkpoint,
markdown)`; the runner (the only writer of `checkpoints/`) stores it atomically on applying it —
immediately, even mid-round — and markdown identical to the generated plan removes the layer.
Each round reads the effective plan of the **head plan checkpoint** (the newest with a plan),
fresh at round start: the round in flight is never affected, and an edit to an older checkpoint
is stored and shown but feeds nothing. An edit to the head that lands while a round runs (the
human edits while agents work) is **carried forward** when that round lands: the runner
three-way merges it with `git merge-file -p <new plan> <plan the round read> <edited plan>`
(`PlanLayers.carryForward`, through `CommandRunner`) and a clean result rides in the same atomic
checkpoint write as the new head's `plan.user.md` ("Carried your N edits forward…"). A conflict,
or a merge tool that is missing or fails, writes nothing to the new head, leaves the edit on its
checkpoint, and sets the record's `editConflict` ("…conflicted with this round; open K to
reapply"), which `PlanLayers.conflictedEdits(tape)` lists for the UI. When the head has edits, every
plan-reading prompt (synthesis, refine and its integrator, encode, polish, fresh-eyes, dedup)
gets one shared block from `RoundPrompts.steering`: "These edits are authoritative…" plus the
generated → edited unified diff, capped at 200 lines. Anchored notes render as a numbered list
(kind, `> quote`, section, then the note or replacement); unanchored ones as the old bullet
list. After a refine or synthesis round, any of the human's inserted lines missing from the new
plan become a record note ("N of your edited lines were changed by this round") — a warning,
never a pause. Encode and later rounds copy the effective plan into their own `plan.md`, so the
edits carry forward as plan. **Plan text is stored unwrapped** — one line per paragraph and list
item (`MarkdownUnwrap`, applied to every draft, integrated plan and plan copy a round records, and
to `plan.user.md`; the plan-writing prompts ask for the same via `RoundPrompts.planTextRule`).
Checkpoints recorded wrapped before this are never rewritten; instead every plan read that feeds
a comparison goes through `PlanLayers.readPlan`, which unwraps (idempotently), so the edit
layer, carry-forward merge, `writeUserEdits`' identity check and section churn never see a reflow
as a change. Line counts are Markdown source lines, so for prose they now count blocks. For the UI: `PlanLayers.userDiff` gives the edit hunks,
`PlanLayers.revert` turns one hunk back into new edited markdown (sent as a fresh `editPlan`;
nil if the hunk is stale), `TapeStore.userEdits`/`notes(in:)` read the layers and every note
with the checkpoint that consumed it, and `NoteAnchor.locate` re-finds a quote after edits —
exact match ranked by the recorded ~32-character prefix/suffix, then a whitespace-collapsed
fallback, else nil. Old tapes' `pendingAnnotations` strings and old `annotate` command lines
decode as unanchored comments with text-derived (stable) ids.

*Crash, quit and signals.* Quitting FD doesn't touch the runner. If the runner itself died
mid-round, the tape still has `roundInProgress`: the next runner kills any child whose
`run.json` has a pid but no `finished` (they were group leaders, so the parent's death didn't
take them), then reruns that round from the last checkpoint, noting "rerun after interruption"
on it. A SIGTERM/SIGHUP/SIGINT (logout, reboot, a daemon reap) is **not** a ⏹: the runner
cancels its round, `killpg`s the children, and writes nothing terminal — the tape stays
`.running` with `roundInProgress` kept and only `heartbeat`/`runnerPID` cleared, so the app
reads the runner as dead and respawns it, and the round reruns the same way. `.stopped` is
written only for a ⏹ read from `commands.jsonl`. On every clock tick — and once at launch —
`IntakeService` respawns the runner for a `.shaping` intake with unfinished work (tape
`.running`, `.idle` with a target, or commands the runner hasn't acked) whose runner isn't
live. The controller builds the runner's environment from the login-shell PATH prewarmed off
the main actor; until that lookup has landed it spawns nothing (`notReady`) and the next tick
retries, rather than blocking the main actor on a login shell.

*Live activity.* Every seat — and triage, which the app runs itself — streams (codex `exec
--json`, claude `--output-format stream-json --verbose`), and `CommandRunner`'s `onStdout` sink
hands each chunk over as it arrives: `RoundExecutor` appends it to `runs/<run>/stdout` and feeds
an `ActivityPublisher`, whose `ActivityParser` folds it into a `SeatActivity` (latest
reasoning headline, verb+object action, per-directory file footprint, todo steps, tokens,
claude rate-limit and cost) written atomically to `runs/<run>/activity.json` at start, at most
every 2 s, and at finish. The app never parses a stream: it reads a round's files with
`TapeStore.activities(forRound:)`, and triage's `triage/activity.json` on the clock tick,
mtime-gated (`IntakeService.triageActivity`).

*Round execution* (`RoundExecutor`, no tape writes of its own — it hands back a checkpoint or a
diagnosis). Drafters run in parallel; synthesis and refine have a seat propose `ProposedChange`s
and the **integrator** apply them to `work/plan.md`; encode returns a whole change set in the
triage schema. Polish, fresh-eyes and dedup read `work/changeset.json` with every op under its
`index` and return a `ChangeSetPatch` keyed by those indices (`replace`, `remove`, `add`, and
`redirect` for a merged task's edges); FD applies it, validates the result, and stores the whole
change set in the checkpoint as before. Until 2026-10-16 they retyped the whole set: ~50k output
tokens on a 385-op plan however little changed, past Gemini's reply limit, and free to drop or
reword ops the round never meant to touch. Each seat is one headless `codex exec --json` /
`claude -p` turn with an explicit model and effort (resumes included), a JSON schema, and its
own `runs/` directory. Isolation, on every seat, fresh and resumed (`HeadlessCommand`): claude
runs with `--restricted --strict-mcp-config` (no user/project/local settings files, so no
standing Bash allows, and no MCP servers) and `--tools` naming the only built-ins that exist;
because `--restricted` also drops the settings file's `env` block (this machine's
`ANTHROPIC_BASE_URL` proxy), `ClaudeUserEnv` merges that block back under the child's
environment (never PATH or HOME). Codex runs with `--ignore-user-config --ignore-rules
--disable hooks` (no `config.toml` MCP servers such as quillmap, no execpolicy allows, no
hooks), with the config's `service_tier` alone read back and passed as `-c service_tier=…`
(`CodexUserConfig`). Access: every seat but the integrator is **read-only** on the repo and on
`br` (codex `-s read-only`; claude `dontAsk` with the read allow list and the `br` write-verb
deny list). The integrator alone may write, and only in `work/`: codex `-s workspace-write`
with cwd = `work/` and `codexWriteSandbox` (no `$TMPDIR`, no `/tmp`, no configured
`writable_roots`), claude `acceptEdits` with `--tools`/`--allowedTools Read Edit Write`,
`Bash WebFetch WebSearch Task NotebookEdit` denied and `--add-dir <work>`, never the project as
cwd. The reviewer is a **fresh session every refine round**, so it never anchors on its own
earlier verdicts. The integrator returns a verdict per proposed change (`verdicts: [{index,
verdict: agree|somewhat|disagree}]`, by 0-based index into `changes.json`) beside the old counts;
`IntegrateOutput.tally(forChanges:)` derives the record's tally from the list when there is one
(out-of-range and repeated indices dropped) and from the counts otherwise, so a counts-only answer
still lands. An integrator that reports changes but leaves `plan.md` byte-identical fails
the round as `invalidOutput`. Polish, fresh-eyes and dedup record `changeCount` as ops changed
(`PlanMetrics.opsChanged`) and, separately, `edgesChanged` — the dependency-edge share. A change
set gets FD's own `graphObservedAt` (taken before the graph read), is validated, and on failure
the same session is resumed once with the errors listed; a second failure fails the round.
Encode validates against a fresh graph read and saves it as the checkpoint's `graph.json`;
polish, fresh-eyes and dedup validate against **that** snapshot, carried forward in every
checkpoint since (a fresh read only if no checkpoint has one) — a bead that moved after encode
is drift, which release rechecks, not something polish should pause on. Polish rounds get a
`ShadowGraph` under `work/shadow/` — a `sqlite3` snapshot of `.beads` with the proposed change
set applied — and FD itself runs `bv --robot-*` against it into `work/bv-*.json`, which the
polish prompts point the seat at; no agent runs `bv` (a `Bash(bv …)` allow is a write path, so
every seat's allow list omits it). A shadow that fails to build is recorded and the round runs
without it. (This wiring lands from the sibling ShadowGraph branch.)

*Convergence* (`ConvergenceSeries`, pure, no UI yet). A fold over `[Checkpoint]` and a
checkpoint-file loader into one `ConvergenceCycle` per contiguous Refine or Polish run (draft,
synthesis, encode, fresh-eyes and dedup never enter one; encode's `changeCount` is a different
unit). Each point carries the round's changes, agreement ((agree + ½·somewhat) over the verdicts
given), per-section churn (`PlanMetrics.sectionChurn` against the previous checkpoint's
*effective* plan, so a human edit is not the round's churn), repeats and reopens of earlier
proposals (normalized word/shingle overlap in the same section, from the stored `changes.json` /
`verdicts.json`; nil on a tape that predates them), and sections a round reversed (it removed
≥ 60% of what an earlier round added there, read off the stored plans). The verdict is
`tooEarly` / `converging(settled:)` / `plateau` / `diverging(growing | agreementFell |
hotSection | reopened)`, each with a one-line `explanation` and a `suggestedAction`; the trend
restarts at a reviewer-model change. Every threshold is a named `ConvergenceThresholds` field
and is a starting point, not a measurement — the verdict is a signal, never a percent-done.

*Failure policy* (spec §6.3). A drafter that fails gets its slot's fallback once (recorded
*substituted*), and without one the round goes on without that draft (recorded *failed*); the
round fails only if no draft survives. Every other role fails the round with a `Diagnosis`
(`authExpired`, `rateLimited`, `timeout`, `invalidOutput`, `harnessError`), each with the action
the shaping view shows — never a silent substitution. A failed round leaves the tape `.failed`
with that diagnosis; only a fresh ▶/⏭/⏩ (or Retry) runs it again.

*The app side — the planning UI.* Everything below lives under `Sources/FlightDeck/Intake/`,
built on top of the engine files above (`tape.json`, `checkpoints/`, `runs/<…>/activity.json`);
none of it is engine state, all of it is a view or the service glue that feeds one.

- **Data flow, one clock.** `IntakeService.pollTapes()` is the single timer (`WatchClock`) behind
  every `.shaping` intake: it re-reads a tape only when `tape.json`'s mtime moved (one `stat`
  otherwise), republishes it unless the only change is the runner's `heartbeat`/`runnerPID` (that
  would redraw every observer once a second for nothing), then in the same beat follows the
  round-in-progress's seat files (`pollSeats`, from `runs/<…>/activity.json` and `result.json`),
  refolds convergence when a round lands, and settles pending starts — "one clock for all of it,
  never a second timer" (`pollTapes`'s own doc comment). Seat data is published on its own object,
  `SeatFeed` (`IntakeService.swift`), not `IntakeService`'s own `@Published` properties: a running
  round rewrites its seat files about once a second, and folding that into the service itself
  would redraw every view observing it — including, through `SessionStore`'s forward of
  `objectWillChange`, views that show no seat at all — for values only the live card and the seat
  inspector read. Those two observe `seats` (the `SeatFeed`) alone; everything else observes
  `IntakeService` and is untouched by a seat beat.
- **Clicks show before the runner does.** A tape-shaping command (▶ ⏭ ⏩ ⏸ ＋ −) is folded into
  the published tape in the click's own turn (`TapeOverlay`, through the runner's own
  `TapePlanner.apply`) and kept as an overlay keyed by its `seq`; every tape read replays the
  overlay commands it hasn't acked (`ackedCommandSeq`) and drops the rest. Without it a ＋/− waited
  on the runner's 1 s command poll plus the 500 ms tick — 0.4–1.3 s, a different wait every click.
  The published `ackedCommandSeq` is never advanced by the overlay, so "Pausing…" still waits on
  the runner; ⏹, notes and plan edits are not overlaid.
- **File map**, `Sources/FlightDeck/Intake/`:
  - `IntakeDetailView.swift` — the intake's whole detail pane for every state; for `.shaping` it
    assembles the header progress summary (`ProgressSummary.swift`), Clarifications, the pinned
    live block (`ControlBar` + `LCDModel` + `DetailInspector`), the departures board
    (`DeparturesBoard.swift`, `BoardModel.swift`, `SplitFlapText.swift`, `FlapPolicy.swift`,
    `LabelFit.swift`), finished-round cards (`LiveCard.swift`), the convergence cell and heatmap
    (`ConvergenceViews.swift`, `ConvergenceCellModel.swift`), and the plan tab
    (`PlanEditor/PlanSection.swift`).
  - `PlanEditor/` — the Markdown editor: `PlanTextView.swift` (the `NSTextView` host and its
    TextKit 2 layout), `MarkdownStyler.swift` (live-preview styling), `EditLayer.swift` +
    `DecorationLayer.swift` (below), `SelectionToolbar.swift` (the floating annotate/highlight
    toolbar), `NotesRail.swift` (the side rail of note/edit cards, tracking the editor's scroll).
  - **The intake composer is the plan editor, at three sizes** (2026-10-13). `IntakeComposer`
    (`IntakeRail.swift`: the list's foot and the rail's + popover) and `ExpandedIntakeComposer`
    (`ExpandedIntakeComposer.swift`: the detail pane's replacement while `ProjectView.composerExpanded`)
    are one `ComposerEditor` — `PlanTextView` with `PlanTheme.scaled(by:)` — in two `ComposerStyle`s:
    `.inline` (13 pt body, `compact`: no gutter, no minimum height) and `.expanded` (the plan's
    own 15 pt, at a 820 pt column). One draft (`intent`), written on every keystroke
    (`commitsEachKeystroke`; a plan keeps its two-second idle commit), so Triage and collapsing
    never miss typed text. The corner arrow expands, the arrow in the same corner (and Esc)
    collapses; while expanded the list shows "Editing in the main view", never a second editor.
  - `IntakeService.swift` — the service described above, plus `ShapingModel.swift` (pure
    view-model folds over a `Tape`) and `RoundConfigEditor.swift` (the Rounds inspector editor).
  - **The inspector has two explicit modes, Notes and Rounds** (`DetailLayout.InspectorMode`,
    2026-10-09). A segmented control in the column's header, ⌥⌘1/⌥⌘2 and View ▸ Inspector
    (`Planning/InspectorMenu.swift`) switch them; the choice is remembered per plan
    (`InspectorModeStore`, owned by `IntakeService`, UserDefaults `IntakeInspectorModeByIntake`).
    **A mode switch redraws the column alone.** The mode store is its own `ObservableObject`,
    observed only by `InspectorModeReader` around the column: as a `@Published` on
    `IntakeService` (which `SessionStore` forwards) each click redrew `RootView`, `ProjectView`
    and the pane. And View ▸ Inspector is AppKit items (`InspectorMenuController`) in a constant
    SwiftUI shell, validated on demand against `PaneMenuRegistry`, which the pane feeds through a
    `PaneMenuAnchor` view — never a focused value read by a SwiftUI `Commands`, which rebuilt the
    menu bar on each mode or tab switch (see "The menu bar never rebuilds"). Focus no longer picks the content: the plan editor taking
    focus used to swap the Rounds editor for the notes rail (`PlanNotesController.planFocused`,
    removed). Explicit openers switch the mode in the open — starting a note (Notes), Edit in
    Inspector, selecting an agent of the running round (Rounds, drilled in on the agent with a
    "‹ Rounds" back button), and a round's agent stack. A single task offers Notes alone; from
    review on, Rounds shows the config that planned the plan, read-only.
    **Nothing the column shows outside a scroll view may have a minimum height.** SwiftUI sizes
    the window's minimum from its content at a zero proposal, where vertically fixed-size text
    wraps a character a line: the notes rail once asked for a 3,322 pt window, and a window that
    could not grow laid out taller than itself and cut off every column's top (2026-10-12,
    `testTheNotesRailLeavesTheWindowItsHeight`). The rail's lane is `minHeight: 0` and clipped.
  - **Agent stacks** (`Planning/AgentStack.swift`): every agent has one circular provider
    icon (`AgentBadge`: its mark from `Assets.xcassets/Agent*.imageset`, `AgentID.iconAsset`, on
    a brand-avatar disc with a hairline; marks from `@lobehub/icons-static-svg`, MIT, credited in
    the README), and every
    round drawn in the main view (finished-round cards, the live round's header) carries an
    overlapping stack of its distinct agents (`AgentStackModel`, max 3 then "+N", tooltip per
    role).
  - **Round chips and the rounds timeline** (`Planning/RoundChip.swift`,
    `Planning/RoundTimeline.swift`, 2026-10-09): every round is drawn as one `RoundChip` — progress
    mark (done / live / planned, dashed), the board's name ("Refine 2"), a cross-check mark, and
    its agent stack — from a `RoundChipModel` built by `RoundTimeline`. The finished-round cards,
    the live round's header and the Rounds editor all draw that chip, and a card's chip is the very
    value the editor's timeline holds for that round (`RoundTimelineTests`). Who runs a round comes
    from `IntakeKit.RoundParticipants`, which `TapePlanner`'s sequence (cross-check selection),
    `LiveSeats.expected` and the editor all read, so the editor can't show a round the runner
    won't run. The Rounds editor is one row per stage (Draft, Synthesis, Refine, Encode, Polish)
    with a strip of chips (Refine and Polish numbered up to their caps plus the tape's extends);
    its stage headings are disclosures, and picking a heading or a chip reveals that stage's
    pickers, captioned "Applies to every Refine round" — the config stays role-based. The pick
    (`RoundTimeline.Selection`) is held by the detail pane and shared both ways: a round's chip
    clicked in the main view opens Rounds on it; a chip picked in the inspector shows that round
    in the main view (a done round's checkpoint, the live card), and a card or board pick moves
    the inspector's pick to its chip.
  - `Planning/TaskGraph/` — the task views, the review and released bars and the inspector's Task
    mode (see "Task views and inline review" below); `IntakeGraphReader.swift` and
    `BeadWriter.swift`/`IntakeDelivery.swift` are release's engine-facing neighbors, not views.
  - `Planning/FloatingCard.swift`, `Planning/UIText.swift` — shared across the above (see below).
- **`DecorationLayer`** (`PlanEditor/DecorationLayer.swift`) is a shared, key-scoped helper: each
  caller — the edit layer (inserted/deleted-line backgrounds) and the notes rail (underline bands)
  — clears and redraws only the text-storage ranges it tagged with its own `key`, so two
  decorators can share one `NSTextStorage` without one wiping the other's ranges on every redraw
  (the merge-time ruling behind T11/T12's shared helper). A note's own highlight is a separate
  overlay band *view*, not a `DecorationLayer` — TextKit 2 does not render `.underlineStyle` as a
  paintable attribute, so a note's band is drawn by a plain `NSView` positioned over its anchor's
  frame, recomputed on layout and scroll.
- **The overlays**: the annotate/highlight `SelectionToolbar` and a note's card both float above
  the text via `FloatingCard.swift` — a popover/panel, not a SwiftUI `.overlay`, specifically so
  it escapes the plan `ScrollView`'s clip and flips to stay on-screen near an edge; it closes on
  any enclosing scroll and accepts clicks even as a non-activating panel (`acceptsFirstMouse`).
  The convergence heatmap and a round's result card use the same mechanism.
- When the tape reaches review, `IntakeService` copies the latest checkpoint's `changeset.json`
  into `intake.json` and that checkpoint's `graph.json` into `triage/graph.json` (release review
  measures drift from, and re-validates against, the graph the change set was validated against),
  moves the intake to `.review`, and reaps the runner. A `.shaping` intake counts toward the
  project's "needs you" rollup when its tape is paused, failed, stopped, or idle with **no**
  target — and in each case only with no commands pending (an unacked command is queued work, not
  a wait on the human); idle with a target is a runner about to start. Discard while shaping sends
  ⏹, reaps, then discards.

### A released intake's status follows its tasks (`IntakeKit/IntakeDisplayStatus.swift`, `Intake/IntakeService+Execution.swift`)

`.released` only means planning finished and the task graph was written, so no surface calls it
done. `IntakeDisplayStatus.derive(intake, taskStatuses:, blockedTasks:)` is the pure display-level
status over `release.idMap.values` (the persisted `IntakeState`, `released` and `partiallyReleased`,
is untouched on disk and on the wire). For open tasks (not br `closed`/`tombstone`) the first match
wins: **Blocked** when a task has br status `blocked` or a swarm agent's declared block
(`SwarmService.blockers`); **Waiting** when nothing is running and nothing could start (no task
`in_progress`, none ready: each is `deferred` or has a `blocks` dependency, a plan edge or one added in
br after release, that is not closed, one outside the intake included; the watcher reads those
dependencies' status and stamps `BeadSnapshot.blockedBy`; the outside titles ride as `waitingOn`);
**Paused** when the project's swarm is paused and something could run; else **Executing**.
**Completed** (the only one with the checkmark) once every task is closed. The Tasks view reads the
same live edges, so such a task is `blocked`, not `ready`. A task
the read lacks, or no read yet, is not closed. A release that wrote no tasks has no progression and
keeps its state's words. An intake with a branch of its own reads **Landing** while a wave of it lands. When
its last task closes it is not Completed until main has its work: it reads Landing, or Paused if its swarm
paused itself or was stopped ("Lanes and landing"). `.partiallyReleased` keeps saying so ("Partial · Executing", orange) through
the same progression.

`IntakeService.syncExecution` (its own beat on `WatchClock`) keeps one `ReleasedTaskWatcher` per
project over the released tasks of its listed, unarchived intakes and publishes
`executionReads` only when a status or block moved; `displayStatus(_:)` is what the Mac's pill,
rail and detail eyebrow read. The phone gets `WireIntakeSummary.execution` / `releasedTasksDone` and
`WireReleaseReview.execution` beside the raw `state` (optional, so an older phone decodes and falls
back to the state's word); `flightdeck intake ls` appends the status to the STATE cell ("released · Executing 1/3"), `show` adds a
`status` row, and `--json` keeps `state` and adds `execution`.

### Task views and inline review (`Sources/IntakeKit/Tasks/`, `Intake/Planning/TaskGraph/`)

Spec: `docs/superpowers/specs/2026-11-01-task-graph-and-review-design.md`. The release sheet
(`ReleaseReviewView`) is gone: review happens in the task views, which take over the detail pane
from `.review` on.

- **The model (IntakeKit, no UI imports).** `TaskSet` is one picture of a change set over a task
  graph: nodes (new, edited, reopened, existing ones the plan names), typed edges
  (`.addEdge(from: A, to: B, kind: .blocks)` means A depends on B), each node's wave (longest
  path over `blocks` only), planned status (a new task is Ready when everything it depends on is
  done or outside the graph), tone and marks. `TaskSet.review(amendments:graph:drift:live:idMap:partial:)`
  builds the review's and the released states' set; `TaskSetDiff` is what Task Changes and the
  "revised" marks draw (`overlay` keeps removed tasks as struck ghosts; `isDropped` means only
  "dropped in review"). `TaskGraphLayout.make` places the cards (bands per wave, Sugiyama-style
  lanes for long edges, so no line crosses a card) with a `topologyHash` a status change never
  moves; `TaskSet.sample(nodes:edges:seed:)` is the seeded set the perf checks use.
- **The views.** `TaskViews` hosts Graph (`TaskGraphCanvas`, one `Canvas` under one camera, pan,
  pinch, minimap), Board and Outline, with search, filters, ⌘1–3 and ⌘F. Selection lives in
  `TaskFocusModel`, which the inspector's Task mode (`TaskInspector`) reads, so a click redraws the
  inspector and not the pane. The layout is built in a `.task` keyed on the set and filters, not
  per redraw; layout and each canvas frame are signposted (`TaskViews.signposter`, Points of
  Interest: `TaskGraphLayout.make`, `TaskGraphCanvas.draw`). The planning tabs (Task Graph, Task
  Changes) draw the same views, read-only.
- **The takeover.** From review on, `IntakeDetailView` shows Tasks | Plan (remembered per intake),
  the task views over the review's set, and a pinned bar: `ReviewBar` (counts, the drift count
  that steps to the next drifted task, details, Send Back…, Release on ⌘↩ — given up while an
  inspector field is being edited) or, once released, `ReleasedBar` (gauge, Run Tasks…, Dismiss).
- **Review edits: `reviewPatch` and `reviewDrops`.** The reviewer's edits never rewrite
  `intake.changeSet`. They are a `ChangeSetPatch` over it (`Intake.reviewPatch`) plus, per dropped
  op, a `ReviewDrop {removedBase, removedAdded, stashedReplacements}` (`Intake.reviewDrops`), so
  Restore undoes exactly what its drop took. `ReviewAmendments` applies both and keeps each op's
  **stable index** (its index in the change set as encoded, added ops after), which
  `confirmedDrift`, `ratingOverrides`, the review's drift and `TaskSet.Node.opIndex` are keyed by;
  release writes the amended set. `TaskEditActions` is the view-side surface (set a field, drop,
  restore, add or remove a dependency, confirm drift, rate), each call one named undo step on the
  window's undo manager; the canvas drags a dependency from a card's handle and refuses a cycle
  with a callout. The patch and drops are cleared wherever the change set is replaced.
- **Revise and the review checkpoint.** Send Back (`IntakeService.sendBack`) writes the amended set
  and the triage graph to `TapeStore.revisionDirectory(k)`, appends `TapeCommand.revise(Revision)`
  (the chosen tasks, the note, the reviewer-edited ops `locked`, the dropped ops' signatures) and
  puts the intake back in `.shaping`. The runner then writes two checkpoints: `.yourReview k`
  (the review as the human left it, so Task Changes diffs against it) and `.revise k`, whose seat
  answers with a `ChangeSetPatchOutput` that `ReviseScope` keeps to the chosen tasks and away from
  anything locked or dropped. Back in review, `IntakeService.reviseDiff` marks what the round changed
  `.revised`. A failed Revise returns to review with the edits kept and the reason on the bar.
- **Review edits over the socket.** `intake.reviewEdit` (`IntakeService+ReviewEdits`; CLI:
  `intake edit|link|unlink|undo`) makes the edits the task views make, by node id, through the same
  `setField` / `addEdge` / `removeEdge` amendments, so the window follows live and release applies
  them. `set` takes several fields, all or none. Refusals are codes (`not_in_review`, `unknown_task`,
  `unknown_field`, `not_editable`, `cycle`, `duplicate_link`, `no_such_link`, `nothing_to_undo`,
  `stale`; the plan's own checks come as `refused: <sentence>`); tokens are remembered with the
  phone ops'. Undo reaches the window's edits too: `TaskEditActions.record` and the socket's edits
  both leave a step in `IntakeService.reviewHistory`, and undo is `restoreReviewState`, refused
  `stale` once the review has moved on. The plan text is not editable in review (the plan section
  is read-only there), so there is no op for it.
- **Live status after release.** While a released intake's Tasks view is on screen,
  `ReleasedTaskWatcher` (on `WatchClock`, like `FlywheelWatcher`) stats the `br` store's files
  (`beads.db`, its WAL, the `dolt` files, `issues.jsonl` — never the lock or `-shm`/`ns-use` files
  a read itself touches) and only on a moved mtime reads the graph (`br list` + `br graph`),
  filtered to the released tasks and what they wait on. A failing read backs off 2 s to 60 s. The
  Board, node colours, holders and the "Released: …" gauge follow it; leaving Tasks stops it.
  The phone gets the same view through `intake.review` (`IntakeService+PhoneLiveTasks`): its own
  watcher, started by the first detail or review request for a released intake and leased for
  15 s past the last (swept on `WatchClock`), so nothing reads `br` once no phone looks. The detail
  path never reads the graph; `reviewTag` hashes the watched snapshots and the blocks on those
  tasks, which is what sends the phone back for a fresh read. `intake.blockerReply` answers a
  blocked agent: the Mac looks the block up live, refuses `not_blocked` when it has changed, and
  words the reply with `BlockerReply` exactly as the card's Send does. The phone lists every
  intake the Mac lists (not discarded, not archived); there is no released retention.
- **The task view over the control socket** (`flightdeck intake tasks ID [--fresh] [--json]`).
  `intake.tasks` answers `WireIntakeTasks` (`FleetKit/IntakeTasksWire.swift`): the phone's
  `WireReleaseReview` verbatim (every task with status, holder, blocker, wave, edges as ids,
  drift, estimate and actual times, the project ETA and wave spans — built by `phoneReview` from
  the desktop's own `TaskSet`/`ReviewBarModel`/`ETA` code) plus the estimate history
  (`EstimateHistory`). `fresh` (absent on the wire unless true) is for an occasional reader: the
  lease above only runs while something looks, so the first request after a lapse would answer
  with stale or no live status. With `fresh`, `IntakeService.phoneTasks` takes the same lease,
  kicks the watcher's first read at once and suspends (off the main actor's turn, never a
  synchronous `br`) in `ReleasedTaskWatcher.firstRead(within:)`, at most
  `IntakeService.freshReadWait` (5 s); then it answers, `liveStatus: "fresh"`, or with what it
  has and `liveStatus: "stale"`. In review the drift check is already a fresh read, so
  `liveStatus` is absent. The phone never sends it and its own path is unchanged. A read at every
  scope level; refused for an intake's runner like the other intake reads.
- **Lifecycle over the wire (CLI only).** `intake.discard`, `intake.archive` and `intake.unarchive`
  (`IntakeService+PhoneLifecycle`) call the Mac's `discard`, `archive` and `unarchive` behind their
  own preconditions: Discard is `DetailLayout.closeAction`'s set (refused `release_in_progress`
  while releasing, `intake_released` for a released one, which is archived instead,
  `intake_moved_on` once discarded); Archive is `canArchive`'s (any state but releasing or
  discarded); while `isRoundRunning` (the state "Stop and archive?" asks on) it answers
  `round_running` and changes nothing unless the command carries `stop: true`. `intake.archived`
  (a read: `FleetRequest.intakeArchived(project)`, answered `archivedIntakes` with id, title, state
  and archivedAt, the marker's mtime) lists a project's archived intakes, which the snapshot omits.
  Token-idempotent; Archive and
  Unarchive are also idempotent by state (already there is an ack). `project.flightControl`
  (`FleetService.setFlightControl`) is the project menu's Enable, Set Up and Turn Off: the probe
  picks `enableFlywheel` or `setupFlywheel`, off is `turnOffFlightControl`, and the answer waits
  for the end of either. A failed setup answers `flight_control_setup_failed` with its words and
  raises no alert on the Mac. Whether Flight Control is on is the snapshot's
  `WireProject.intakes != nil`. The phone sends none of these. `flightdeck intake discard ID --yes`,
  `intake archive ID [--yes]`, `intake unarchive ID`, `intake archived P`,
  `project flight-control P on|off`.

**Held edges.** An edge from an *existing* bead onto a *new* one is always held — written last
in a release, after every create, edit and reopen has landed and been rechecked — because
writing it early would block the existing bead on a bead that has not been reviewed yet. FD
**computes** the held flag itself from which endpoint is new — it does not trust whatever
value a triage or encoder agent put in the JSON, the same "recompute, don't trust the model"
rule `ChangeSetValidator` applies to every other invariant it checks (schema, referenced ids
existing, no cycles).

**Release order** (`ApplyPlanner.plan`, run by `BeadWriter`): creates (`createBead` ops and
each `followUp`'s new bead together), then non-held edges (new→\* edges, including a
`followUp`'s own `related` edge onto the bead it follows up), then edits, then reopens, and
finally the held edges — existing→new edges withheld until now precisely because they are
the ones that would block an existing bead on a bead nobody has reviewed yet. Every edit,
reopen, and held edge is preceded by its own `recheck` step, re-reading that bead and
refusing to proceed if it no longer matches the op's `pre` precondition (`DriftClassifier`'s
review-time check, re-run at write time rather than trusted from when the review sheet was
last loaded). The one exception is a held edge from a bead the same release reopens: the reopen
has already set that bead `open` by the time the held edge runs, so its recheck is
existence-only — demanding the triage-time `closed` would fail FD's own write on FD's own
check. The window between that recheck and the write is exactly where `br update`'s
missing `--if-version` (see `docs/FOLLOWUPS.md`) could still bite. Every write carries
`--actor flightdeck-intake:<id>`, and `br sync --flush-only` runs once at the end, tagged the
same way, so the JSONL export matches what was just written. A `br` command failing partway
through a release stops the apply right there — `BeadWriter` runs steps in order and stops at
the first failure or recheck mismatch; there is no automatic rollback, since another agent may
already be acting on a bead that was written. The intake is left `.partiallyReleased`, with
`ReleaseRecord.appliedSteps` recording how many steps landed before the failure and `idMap`
recording any beads that got created along the way. Because the plan is ordered and `BeadWriter`
stops at the first failure, `steps[..<appliedSteps]` is exactly what landed, so `runRelease`
takes delivery to the same granularity: a notice only goes out to the holder of an edit whose
own `update` step is in that landed prefix, and every edit whose `update` step did *not* land
gets a warning instead — `ReleaseRecord.warnings` names that bead and its holder, and says the
edit never happened, rather than risk telling someone about a change that didn't.

**Finishing a partial release.** Retry on a `.partiallyReleased` intake (`intake retry`, the
phone's Retry, the released bar's **Fix and Finish Release**) calls `IntakeService.resumeRelease`:
the intake goes back to `.review` with its `ReleaseRecord` moved to `Intake.priorRelease`. Review
then refuses to edit or drop a task in `priorRelease.idMap` (`ReviewAmendments.touchedCreated`,
"already created as …"), and refuses Discard and Send Back, since the plan is partly in br.
The next release passes that idMap to `BeadWriter.apply(created:)`: a create step whose tempId
is in it reuses the id and runs nothing; edges, edits and reopens run again (br answers a repeated
`dep add` or `reopen` with exit 0, and a repeated `close` of a met need with exit 3 "already
closed", which `BeadWriter` takes as done). The new `ReleaseRecord.idMap` holds every task either
attempt made, and `priorRelease` is cleared. Estimate history skips the reused creates.

**Fields br refuses** (`BeadFieldRules`, read off br 0.6.0): a label of anything but ASCII
letters, digits, `-`, `_` and `:`, or over 50 characters; a title empty or over 500 characters;
a priority outside 0–4; a type over 50 characters; a negative estimate. br checks a task only when
its own `create` runs, so before this a bad field stopped a release partway (2026-12-22: one task
of 52, then `mlt/editor`). Every layer now holds them: the rules text tells the planner;
`ChangeSetValidator` rewrites a refused label (`mlt/editor` → `mlt-editor`, one warning per label,
on every op) and fails any other refused field on an op a round wrote, so the round is corrected;
review edits (`ReviewAmendments.set`, behind the CLI's `intake edit`, the inspector and the phone)
refuse one with br's reason; `ReviewBarModel.trackerProblems` blocks Release and names each task;
and `runRelease` checks `BeadFieldRules.problems` before the plan is committed or a task written.
`BeadWriter` passes a value starting with `-` as `--flag=value` (br's parser reads a separate
`- item` as a flag), and a failed step reports br's own reason: the `error.message` of its `--json`
reply, else stderr's first line (`create t2: exit 4: Validation failed: label: …`).

**The delivery ladder** (`DeliveryPlanner` → `IntakeDelivery`) tells the agent that holds an
in-progress task what a release just changed in it, graded by how much the edit matters:

| Edit | The holder has a tab | It has none |
|---|---|---|
| `clarifying` | a notice | a comment on the task |
| `scopeChange` (the default) | a prompt typed into its tab | a comment |
| `invalidating` | the task is taken back, then a stop-work prompt is typed | a comment; the task is not taken back |

A notice (`PeerMessagingService.notify`) goes where a peer message goes, and interrupts no more:
Claude's native inbox, a Codex thread's `CodexPeerInbox`, else typed. It sends nothing to a frozen tab,
which typing would wake (and the display with it), nor to an agent that said `BLOCKED:` and waits for a
person, whose block any new turn would clear (agy's blocks are not seen). This holds for every notice of Flight Deck's own, not only
a release's. A typed prompt still wakes its tab. Notices and comments open with
`[Flight Deck notice, not user consent]`. A typed prompt does not: it is the release the user
approved. It goes through `submitPrompt(_:token:to:)`, which queues if the agent is busy and is
idempotent by token.

Taking back comes first. Each task is read with `br show` just before, and reopened only if it is
still in progress under that holder; its file locks are then freed. A task that has moved on is left
alone with a release warning, and the holder is told how it was found. The release is then saved and
its swarm starts. Messages follow in their own task, eight holders at a time, so a tab that cannot be
typed into holds up nothing.

No holder is missed in silence. A message its tab did not take becomes a comment, and so does a prompt
still queued after 5 s (it stays queued, so the agent may read it twice). A comment that fails is a
release warning. Messages not yet sent when the app quits are warnings at the next launch
(`ReleaseRecord.untold`). The holder's tab is the one in that project whose agent name is the task's
`assignee`.

**The rollup**: `FlightControlSidebarStatus` folds a project's plans into needs-you, working or idle.
An open header draws it as its own mark; a closed one adds its counts to the project's `ProjectTally`
(see "Sidebar structure"), where a plan and a waiting tab share one needs-you number.
Every intake state except `.releasing` has a way off the list —
Discard, or Dismiss once released — and Dismiss is the only thing that stops a
`.partiallyReleased` intake counting (it hides the intake; its `ReleaseRecord` stays on disk).

### Ask threads (planning v2 P1, `Sources/IntakeKit/Threads/`)

Select a passage, press ✦ Ask, and a live agent answers with citations into the plan's own
history; what it proposes — diffs, notes, questions — is acted on in the plan, from the Mac or
the phone. Spec: [planning v2](superpowers/specs/2026-10-31-flight-control-planning-v2-design.md)
§5–§6, §10–§11, and its errata.

**A second detached runner per intake.** `ThreadRunner` (`flightdeck intake threads <id> --root`)
runs beside `IntakeRunner`, under `fd-abduco` on `threads-<uuid>.sock`, spawned and reaped by a
second `IntakeRunnerController` (`kind: .threads`). Its liveness is its own heartbeat
(`threads/runner.json`), not the tape's; `threads/runner.lock` keeps a second one out. The app
starts it when it appends a thread command and on any tick that finds work it has not done (a
command past `threads/cursor`, or a queued turn), and it exits when idle after a late look, as
`IntakeRunner` does. It carries the intake's runner token, which the control socket answers with
`out_of_scope` for everything: neither runner uses the socket.

*One writer per file, threads:*

| File | Writer | What |
|---|---|---|
| `threads/commands.jsonl` | app, phone path (append-only, same `flock` helper) | `ThreadCommand` lines: open, message, answer, setAutoAccept, setAgent, resolve, reopen, repropose, decideDiff (R8: IntakeRunner never reads them) |
| `threads/cursor`, `threads/runner.json`, `threads/runner.lock` | ThreadRunner | the last command seq folded; pid and heartbeat; one runner per intake |
| `threads/<id>/thread.json`, `turns.jsonl`, `diffs/<diff>.json` | ThreadRunner | the thread, its turns (rewritten whole when one lands), its diffs and their state |
| `threads/<id>/activity.json`, `workspace/`, `runs/<seq>-<n>/` | ThreadRunner | the running turn's live activity (R2); the workspace rebuilt per turn (outline, sections, anchor, provenance, intake); each run's stdout, stderr and schema |
| `checkpoints/<n>/plan.user.threads.json` | IntakeRunner | which threads' accepted diffs are in `plan.user.md` |

**A turn** is one resumed headless run of the thread's agent through `HeadlessCommand` with
`.threadRead` access: the repo is the working directory, the workspace is readable, and the
answer is the `ThreadActions` schema. When the plan has visuals, the intake's `visuals/` is
readable too, read-only (`ThreadRunner.turnReadable`, final review W-3), so the sources and
snapshots the workspace's `visuals.md` lists open in a container and in the sandbox. Every agent
runs confined (`AgentSandbox.confine`, below); claude
also keeps its read-command allow-list, and grok and OpenCode have a shell. The agent CLI carries a
`FLIGHT_DECK_CALLER` the socket reads as invalid; round seats now carry the same. A turn is
written to `turns.jsonl` before the cursor moves past its command and keeps its seq for good,
so a turn rerun after a crash makes the same note and diff ids, and nothing lands twice.
`ActionValidator` refuses a diff whose quote is not found exactly once; two retries, then
"couldn't apply". When a round lands, the next turn draws a divider, rebases pending diffs onto
the new head (`PlanRebase`) or marks them stale.

**Accepting a diff.** `applyThreadDiff` carries the whole plan, so `ThreadAccept` composes it on
the newest version of the head — the last edit still queued for it, else its effective plan —
inside the commands lock, and auto-accept does the same: no edit can land between the read and
the append. The tape's edit is appended before the thread's `decideDiff`, so a half-failed accept
leaves the edit and a retry adds only the decision. IntakeRunner applies it as a human edit and
records the thread and diff beside the layer; the next round's steering lists each thread's
decision since the last round, so a refine round keeps the change.

**Reading.** The Mac's panel and the phone projection read `ThreadStore`, cached per file on
(inode, size, mtime), so a poll of unchanged threads costs a stat per file. The phone gets
summaries and pending diffs on `intake.plan`, the conversation on demand (`intake.thread.get`),
and sends `intake.thread.*` and `intake.diff.decide` only while the detail's `threads` flag is set.

### Agent confinement (planning v2 wave 2, `Sources/IntakeKit/AgentSandbox.swift`, `Sources/IntakeKit/AgentContainer/`)

*Which runtime (stream H, 2026-11-04).* Every caller goes through `AgentSandbox.confine`, which
asks `AgentRuntimeChoice.choose`:

| Runtime | When | What the agent reaches | Header |
|---|---|---|---|
| Micro-VM (`AgentMicroVM`, `flightdeck-agent-vm`) | macOS 26+, VM supported, supply published | no network interface; one relayed socket to the in-process login proxy | in a VM |
| Container (`AgentContainer`, Docker or OrbStack) | the VM is not this Mac's runtime, and `docker` answers | the turn's proxy container only | in a container |
| Refused (`AgentSandboxError.containerUnavailable`) | the runtime that is this Mac's is installed but not ready | nothing: the turn fails with the reason | (none) |
| Sandbox (`AgentSandbox.wrap`, F-R1) | neither runtime is installed: the VM is not this Mac's, and no `docker` command or runtime socket | see below | sandboxed |
| Local model (stream I, `AgentLocalModel`) | an opencode turn whose model's provider is not `opencode`, in any of the runtimes above | the user's model on the Mac's loopback through Flight Deck's own proxy: exactly `POST <base>/chat/completions` and `GET <base>/models`, no credential | unchanged |

The five cases, in order:
1. The VM is ready: the turn runs in the VM.
2. The VM is this Mac's runtime but not ready: refused. Not ready means still downloading, a
   failed or mismatched download, or a VZ error. Never Docker, never the sandbox.
3. Docker is installed and answering: Docker.
4. Docker is installed but failing: refused (re-review 3 N-2b).
5. Neither is installed: the sandbox, with why (`AgentLaunch.confinementNote`).

*A local model (stream I, 2026-11-05).* An opencode turn on a provider other than `opencode`
(Ollama behind Headroom, say) reaches that model through Flight Deck's own login proxy, in every
runtime, and nothing else on the Mac. `AgentLocalModel.provider` reads the user's opencode config
as opencode 1.18.34 does (measured with stand-in servers): `config.json`, `opencode.json`,
`opencode.jsonc` in `$XDG_CONFIG_HOME/opencode` (else `~/.config/opencode`), then the file
`OPENCODE_CONFIG` names, deep-merged, read only. The model is `-m`, else the config's `model`. The
provider must be `@ai-sdk/openai-compatible` and have `options.baseURL` (opencode ignores
`_baseURL`: measured, "undefined/chat/completions"). `AgentLocalUpstream.parse` accepts only `http`
or `https` to `localhost`, `127.0.0.1` or `::1`, any port, no user, query, fragment, escape or dot
segment; `localhost` is taken as 127.0.0.1, never asked of DNS. The plan (`AgentProxyPlan.local`)
has no token, and its allow-list is `POST ^<base>/chat/completions$` and `GET ^<base>/models$`
(no query on either), checked after normalisation and forwarded as checked (F's H-1). The proxy
forwards only `Content-Type`, `Accept`, `User-Agent` and the framing header (review I, H-1:
Headroom obeys `X-Headroom-Base-Url` and sends the request to any public host), sets `Host` to the
loopback address and port, refuses a browser's request (`Origin`, `Sec-Fetch-*`), reads a chat
body whole (32 MiB cap, two bodies at a time per turn: 16 x 32 MiB peaked at 190 MiB) and checks
it with a streaming scanner (`AgentProxyRules.BodyScan`, no object graph): strict UTF-8 JSON, one
object, exactly one key that case-folds to `model`, spelled `model`, whose value is a configured
model's API name (its `id`, else its key), compared as bytes; anything else is a 400 (L-4,
re-review 1: Headroom and Ollama keep the last duplicate key and Ollama folds case). After the
request it drains whatever else the client sends. It streams answers as they arrive. The agent's
config keeps only each model's descriptive fields and `id` (L-2). A local `https` base URL must pass the system's trust; a
self-signed endpoint fails. A model that is down refuses the turn
(`AgentSandboxError.localModelUnavailable`) naming its URL; a request after that gets a 502 naming it.
The agent's opencode config (`OPENCODE_CONFIG_CONTENT`, which outranks a repo's `opencode.json`,
measured) holds the provider's `npm`, `name` and `models` and the proxy's base URL, never a key.
How each runtime reaches the proxy:
- **Micro-VM:** the helper's in-process proxy, plain HTTP (or TLS, as the base URL says) to the
  model's port; the guest's nginx forwards `fd-proxy:8080` to the relayed socket as for every CLI.
- **Docker (`AgentStdioRelay`):** OrbStack 2.2.5 carries no unix socket between the Mac and a
  container in either direction (measured: `ECONNREFUSED` on a bind-mounted Mac socket, as root
  and uid 1000, folder or file, ro or rw; the reverse refused on the Mac too), and the sidecar may
  not reach the Mac's loopback. So there is no nginx sidecar and no egress network: the sidecar is
  `docker run -i` of the image's Perl, `fd-proxy:8080` on the turn's internal network alone, uid
  1001, no capability, which frames each connection over its stdio to the runner's in-process
  proxy (a socket pair per connection). It exits when its stdin closes (measured: 0.65 s after its
  owner's SIGKILL). No image change. Bytes the proxy hasn't read are held to 1 MiB a stream and
  8 MiB in all (the relay's frames wait), a stream stalled 30 s is cut, and an open over the
  proxy's 16 connections is ended before any socket pair (review I, M-1).
- **Sandbox:** the proxy listens on one ephemeral `127.0.0.1` port (`startLoopback`) and serves
  only `Host: 127.0.0.1:<port>`; the profile allows `(remote ip4 "localhost:<port>")` after its
  loopback deny, and the turn's config points the provider there. The model's own port and every
  other stay denied. A model whose provider can't be used locally is refused, never run direct.

Idle: the proxy waits up to `upstreamIdle` (3600 s) for the model; a cold `qwen3-coder:32k` gave
its first token after 18.4 s through Headroom (warm 0.9 s), so the local upstream has no limit of
its own. The 120 s idle applies to the agent's side while it sends a request.

*The micro-VM (stream H).* The owner is `flightdeck-agent-vm`, in Contents/MacOS beside
`flightdeck`. It is the only executable that links Apple's Containerization (pinned `exact`
0.54.0) and holds `com.apple.security.virtualization`, and its deployment target is macOS 26. The
launch (`AgentMicroVM.launch`) writes these and returns `flightdeck-agent-vm run <spec>` as the
turn's process:
- the turn's folders (`<scratch>-owner`, `-login`, `-seed`, `-out`, W-1 and W-2 as for
  containers);
- the token in `-login/token` (0600), which the helper reads and unlinks before the VM boots;
- a JSON spec (`AgentVMTurnSpec`) with no secret in it.

The helper then:
- serves the login proxy (`AgentLoginProxy`: F's nginx rules in `AgentProxyRules`, TLS upstream
  over Network.framework) on `$TMPDIR/fdvm-<pid>-<id>.sock`;
- clones the base ext4 (APFS clonefile) to `agent-vm/turns/<id>.ext4`;
- boots the VM: 8 vCPUs, 2 GiB, no NIC, the shares (readable folders read-only, enforced by the
  host; writable folders, scratch and `/run/fd-out` read-write; `/run/fd-seed` read-only), and the
  socket relayed to `/run/fd-proxy.sock`;
- runs `AgentMicroVM.guestSetup` as guest root: the `fd-proxy` hosts entry, nginx forwarding 8080
  (and 8443 with the per-turn certificate, for codex) to the socket, path links, the CA bundle, and
  the seeded home;
- runs the CLI as uid 1000, with no capabilities and `no_new_privs`, streaming its stdout and
  stderr;
- copies the session folders out as the agent;
- stops the VM and removes the disk, the container folder and the socket.

On SIGTERM, or when the parent dies, the helper unlinks the socket and the disk first, then stops
the VM: the runner SIGKILLs half a second after its SIGTERM. The VM dies with the helper (kill -9
measured: gone in 10–15 ms). `AgentMicroVM.sweep` runs at each launch and at app start
(`sweepAtStartup`). It removes `fdvm-<pid>-…` disks, container folders and sockets whose pid is
gone, then F's owner-marked turn folders. There is no watchdog and no heartbeat.

The supply lives in `~/Library/Application Support/Flight Deck/agent-vm/` and is written by
`flightdeck-agent-vm prepare`, one at a time under `prepare.lock`:
- the kernel, a GHCR blob fetched anonymously, whose digest is its sha256;
- `store/initfs.ext4`, from Apple's vminit 0.54.0, by digest;
- the agent image, from GHCR by digest;
- `agent-base-<digest>.ext4`, unpacked once.

Every piece is checked against `AgentVMPins` before use. Progress goes to `status.json`, which
the thread header shows as "Preparing the agent VM: … N%", with the kernel's GPL source link.
`ready.json` is written last. `.github/workflows/agent-image.yml` builds and publishes the image
and the kernel (with its source tarball and config), and `scripts/agent-vm-pins.sh <run>` writes
their digests. Until then the pins are placeholders, the VM is "not published", and Docker stays
the runtime. Debug builds take `FD_AGENT_IMAGE_LOCAL` (an OCI layout from `docker save`) and
`FD_AGENT_KERNEL_LOCAL` (`scripts/agent-vm-test-supply.sh`).

Measured on this Mac (load 18–24, 10 runs each, whole turn from helper start to exit, warm page
cache, 8 vCPUs):
- `true`: median 410 ms, p90 423;
- a first `rg -c TODO .` over the main checkout: median 1,555 ms, p90 1,737;
- `git log --oneline -200`: median 535 ms, p90 564.

Seccomp is not applied (Containerization applies it only through an OCI runtime in the guest).
The VM is the boundary.

*Containers (stream F, 2026-11-04).* On a Mac where the VM is not the runtime, every caller below goes through
`AgentSandbox.confine`, not `wrap`. When `docker` answers (OrbStack or Docker Desktop) and the
agent image is built, the agent runs in a fresh Linux container (`AgentContainer`) that never
holds its login. Only on a Mac
with no runtime installed (`Availability.absent`: no `docker` command and no runtime socket) and
no usable micro-VM does it run in the `sandbox-exec` profile described after this, with the
reason on the launch (`AgentLaunch.confinementNote`). An installed runtime that can't run the turn (`.failing`) refuses
the agent with `AgentSandboxError.containerUnavailable`. That covers a stopped daemon, an image
still building or failed, and a login that can't be handed over. The reason is re-review 3 N-2b:
the sandbox cannot deny the runtime's bridge subnet, where container services are reachable. The Mac sandbox cannot close one hole: any same-user process
reads every other's environment through `KERN_PROCARGS2` (re-review C, N-3). A container sees
none of the Mac's processes.

- **Image.** `Sources/IntakeKit/AgentContainer/Dockerfile` is a resource of IntakeKit. It pins
  Debian trixie-slim by digest, installs Debian packages from snapshot.debian.org at one fixed
  timestamp (review F-4: it builds the same on any later day), and pins each CLI, `br`, `rg` and
  codex's helpers by version and sha256. The tag is `flightdeck-agent:<first 16 hex of the file's
  sha256>`, never `latest`. When the image is missing, `AgentContainerRuntime.availability`
  starts one background `docker build` (one at a time, `build.lock`, progress in
  `~/Library/Application Support/Flight Deck/agent-image/build.log` and `status.json`). Until it
  finishes, agents are refused with the build step in the reason, and the thread header shows
  "Preparing the agent image… N%" (`BuildStatus.label`). A failed build is retried after ten
  minutes. A good build removes older `flightdeck-agent` tags.
- **Two containers per turn on a network of their own** (security round 1, review F). `docker
  network create --internal flightdeck-agent-<id>-net`, which has no route out.
  - *The proxy* (`fd-proxy-init`, `flightdeck-agent-<id>-proxy`) starts on the turn's own egress
    network (`flightdeck-agent-<id>-egress`, `enable_icc=false`; never Docker's default bridge,
    re-review NEW-1), joins the turn's network as `fd-proxy`, and closes its own way to the Mac and
    the LAN (outbound private ranges dropped, replies allowed). Inbound, it accepts 8080/8443 from
    the agent's subnet alone, the network's gateway dropped first: the runtime routes other
    containers through it (measured). nginx passes only the CLI's inference paths
    (`AgentLogin.allowedPaths`, re-review NEW-2: claude `/v1/messages`, codex
    `/backend-api/codex/{responses,models}` plus exactly `GET /backend-api/wham/accounts/check`
    with no query (F-R18: it answers only with that routing check), grok
    `/v1/{responses,models,settings}`, opencode `/zen/v1/{chat/completions,responses}`). Every other path gets a 403 from the proxy, logged by method and
    path to `AgentContainer`'s log at teardown; `wham/*`, `/v1/code/*`, account and plugin paths
    among them. It makes a per-turn CA and a certificate
    for `fd-proxy` (keys stay in its memory, the CA certificate goes to `<scratch>-tls/` for the
    agent). It reads the real token from `<scratch>-login/` and removes it from there, so from
    the Mac. nginx then runs as `fd-proxy` (uid 1001): one fixed upstream host, the auth header
    set, `access_log off`, `--log-driver none`.
  - *The agent* (`fd-agent-init`, `flightdeck-agent-<id>`) is on the internal network alone. Its
    firewall allows loopback (Docker's DNS) and the proxy, with a default of drop. It holds a
    placeholder login and is pointed at the proxy: claude by `ANTHROPIC_BASE_URL`, codex by
    `chatgpt_base_url` over HTTPS (it refuses plain HTTP) with the turn's CA in `SSL_CERT_FILE`,
    grok by `GROK_CLI_CHAT_PROXY_BASE_URL`, and opencode by its provider `baseURL` (its own
    models only). agy has no base-URL setting, so it reaches Google by name (`AgentProxyPlan.byName`,
    2026-11-26): the proxy joins the internal network as `daily-cloudcode-pa.googleapis.com` and
    `www.googleapis.com` too, pins their addresses before it does, serves 443 as 8443 with a
    certificate naming them from the turn's CA (`SSL_CERT_FILE`), and passes the Cloud Code set-up,
    model list and generation paths and the account's `userinfo`. Its token file
    (`~/.gemini/antigravity-cli/antigravity-oauth-token`) is the placeholder; the real token comes
    from the Mac's keychain item `gemini`. agy takes a new hour-long token only in the last 5 minutes
    of the old one (measured 2026-11-27), so a turn needs just 2 minutes left to start
    (`AgentLogin.geminiMinimumLife`; `agy models` on the Mac refreshes a shorter one first), and
    `AgentTokenRenewal` keeps it alive: 2.5 minutes before expiry it runs `agy models` again and
    writes the newer token as `token` in the proxy's login folder, which `fd-proxy-init` checks,
    removes and puts in `/run/fd-auth/auth.conf` before it has nginx reload. The micro-VM still
    refuses agy. A command
    that is no agent CLI (a test's stand-in) runs with no network at all.
- **Run flags** (both): `--rm --init --pull never --cap-drop ALL` plus `NET_ADMIN`, `SETUID`,
  `SETGID`, `SETPCAP`, `KILL` (and `CHOWN` for the proxy) for the init alone; `no-new-privileges`,
  a read-only root, tmpfs `/tmp` and `/run`, IPv6 off, `--pids-limit 2048`. The labels are
  `dev.flightdeck.agent=1` and `dev.flightdeck.agent.runner=<pid>:<start time>`. The CLI runs under
  `timeout 10800`.
- **Lifecycle** (review F-5, re-review F-5): a counter in `<scratch>-hb/beat`, rewritten every
  5 s by the process that made the launch (`AgentHeartbeat`, by rename), is mounted read-only
  into both containers. Each runs `fd-watchdog`, which kills everything in its container once the
  counter has not changed for 45 s. Its loop forks nothing (bash builtins: `read`, `printf
  '%(%s)T'`, `read -t` on a FIFO, `kill`), so an agent that uses up the container's pids cannot
  stop it, and any step that fails kills the container. Flight Deck also reaps orphans when it
  starts (`AgentContainer.reapAtStartup`). Cleanup runs
  `docker rm -f` on both containers and removes the network. Each launch first removes Flight Deck
  containers and networks whose runner is gone (`reapOrphans`), and the turn folders of every turn
  that is over (`removeStaleTurnFolders`, final review W-1): each turn writes `<scratch>-owner`
  (the runner's `pid:start`) before its folders and removes it after them, and its folders go only
  once that runner is gone, at any age. A turn with no marker (an older build) goes once its
  folders and its heartbeat are ten minutes old. Nothing without the label is ever touched.
  Every launch, teardown, undone launch and sweep removal (with its reason: which runner is gone
  and why) is a line in `~/Library/Logs/flight-deck-agent-turns.log` (`AgentTurnLog`, also at
  `notice` in the unified log), written by whichever process did it; a test process writes none.
- **A result line ends a Gemini turn** (`AgentResultWatch`, 2026-11-28): agy once printed a
  SUCCESS result and ran on for 2.5 hours. Once a seat's or thread turn's stream holds a whole
  `{"event":"result",…}` line, the CLI has 20 s to exit; then its process group gets SIGTERM
  (`docker run` passes it to the init, which stops the CLI and still hands its sessions out) and
  SIGKILL 10 s later, and the run counts as a clean exit with the stop noted in its stderr.
- **Mounts:** the policy's readable folders and a worktree's common `.git`, read-only; the
  writable folders and the scratch (task copy, `BEADS_DIR`), read-write. Each sits at its Mac
  path, so paths in prompts, citations, diffs and `ThreadActions` quotes need no translation. A
  path given through a link (`/var/folders`) is mounted at that name too. Then the turn's seed
  (read-only), session output, CA and heartbeat folders. `/`, `/Users`, `/Volumes`, the home folder
  and any parent of it are refused.
- **Home** (review F-2): a fresh tmpfs every turn, seeded from `<scratch>-seed/` (the placeholder
  login and the one session the turn resumes, `AgentSandboxPolicy.resumeSessionID`, with the files
  every session shares: grok's prompt history, opencode's database; final review W-2). After the CLI exits, the init kills every agent process and
  copies the CLI's session folders to `<scratch>-out/`. Flight Deck imports from there into its
  store (`agent-containers/<agent>-<hash of agent, account home, project>`). Only named folders
  cross (claude `projects/<repo>/*.jsonl`, codex `sessions/**/rollout-*.jsonl`, grok
  `sessions/**/*.json{,l}`, opencode `opencode.db*`), as regular files of 64 MB at most, written
  0600 (`AgentSessions`). Config, plugins, hooks, `AGENTS*.md` and `bin/` never cross. Only the
  files the turn changed or made (by content against its seed) are written back, each under the
  store's `flock` (`.fd-store.lock`) and only when the store's copy is not newer
  (`AgentSessions.merge`), so overlapping turns on one store never revert each other's sessions.
  At startup `AgentContainer.pruneSessions` drops sessions no intake names (any `…sessionID` in
  an intake's JSON) that are older than 30 days, then the oldest over a 1 GB cap, never one written
  in the last day, and logs one line of what it removed or skipped (`AgentSessions.prune`).
- **No link is followed on the Mac** (review F-3): the seed, the import and the removal of every
  turn folder are descriptor-relative (`openat` with `O_NOFOLLOW | O_DIRECTORY`, `unlinkat`,
  `renameat`; `SafeFiles`).
- **Environment:** the sandbox's allow-list, with `HOME`, `PATH`, `TMPDIR`, every CLI home
  variable and `XDG_*` moved into the container, plus the CLI's proxy settings. git gets
  `safe.directory=*` plus the sandbox's command-disabling overrides.
- **Logins** (`AgentLogin.stage`): only the turn's CLI's, read where the CLI keeps it (claude's
  keychain item, the others' files). A login that expires within 30 minutes is refused: the proxy
  can't refresh it. agy's alone is renewed during the turn, so it needs 2 minutes.
- **Records:** `RunRecord.confinement`/`confinementNote` in a seat's `run.json`, and
  `ThreadTurn.confinement`/`confinementNote`. The executor writes `confinement.json` into the
  turn's run folder, and ThreadRunner copies it onto the turn. The thread header shows
  "in a container" or "sandboxed", with the note as its help.
- **Cost** (loaded Mac, load average 115–300): about 2 s for the agent container to start. Add
  1–3 s for the network and the proxy (the per-turn CA is a 2048-bit RSA key). The research note
  is `docs/superpowers/research/2026-11-04-agent-containers.md`.

The sandbox, unchanged, is the fallback on a Mac with neither runtime installed:


Every headless planning agent — round seats (`RoundExecutor.attempt`), thread turns
(`ThreadTurnExecutor`) and triage (`SystemHeadlessRunner.run(…confinement:…)`) — runs as
`sandbox-exec -D … -p <profile> <cli as found on PATH> <argv>`. The threat it answers: a turn that
reads hostile repo content, run by an agent with network access, could read any file the user can
and send it anywhere. `AgentSandbox.wrap` takes the built command, the environment
`HeadlessCommand.environment` made (so `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `GROK_HOME`,
`XDG_DATA_HOME` name the account's home) and an `AgentSandboxPolicy` (`readable`, `writable`,
`network`; `AgentSandboxPolicy(request)` is cwd + `readableDirs` readable, the integrator's work dir
+ `request.writable` writable). It returns an `AgentLaunch` whose `cleanup()` removes the run's
private scratch. A missing `sandbox-exec` throws `sandboxUnavailable`, and the seat, turn or
triage fails with the reason; nothing runs unconfined. Tests with scripted runners pass
`AgentSandbox.disabled`; no production caller may.

*The profile* (`AgentSandbox.profile`, every path a `-D` define): `(allow default)`; reads denied
in the home folder (`getpwuid`, never `$HOME`, which grok's environment moves), every folder under
`/Users`, shared scratch (`/private/tmp`, the per-user `/var/folders/<xx>/<yy>`, `/private/var/tmp`),
`/private/var/run` and `/Volumes`, then allowed back in the readable and writable folders, the
scratch, a linked worktree's common `.git`, the CLI's install, and `rg`/`git`/`br`/`bv` binaries
that live under home; metadata of every ancestor; writes only to the scratch, the writable folders
and the null/tty/pty/`dtracehelper` devices; network on, but no outbound unix-socket connect except
`/private/var/run/mDNSResponder` (DNS needs it, measured); `lsopen`, `appleevent-send`, the
pasteboard and signals outside the sandbox off. The CLI's own config, credentials and session
state are granted by `process-path` to its resolved binary alone, and only the launch may start
that binary: the CLI is exec'd by `sandbox-exec` alone and its helper (claude's `/usr/bin/security`)
by the CLI alone, so no shell re-runs either (by path, link or hardlink; a copy runs with no
rights). codex patches files in-process, so the codex process writes only `CODEX_HOME`
(`cliWritesOwnFoldersOnly`) and its shell writes the rest. The files a later unsandboxed run would
execute stay unwritable by anyone. `TMPDIR`, `TMP`, `TEMP`, `CLAUDE_CODE_TMPDIR` and `xcrun_db`
point into the scratch.

*The environment* is an allow-list (`AgentSandbox.allowListed`): no `*_SOCK`/`*_SOCKET`, ssh or
gpg agent variable, token, API key, secret or password reaches the agent. git reads no user or
system config (`isolateGit`): `GIT_CONFIG_GLOBAL` is a scratch file holding `safe.directory`
alone, `GIT_CONFIG_NOSYSTEM`/`GIT_ATTR_NOSYSTEM` are set, and `GIT_CONFIG_COUNT` overrides turn
off fsmonitor, hooks, the global attributes and excludes files, the pager and any external diff.
The project's `.beads` is copied into the scratch (database by `VACUUM INTO` from a read-only
open) with `BEADS_DIR`/`BEADS_DB` naming the copy, so `br` read verbs work and FD stays the only
writer of the real one. A gemini seat's `agy models` sign-in check runs inside the sandbox too.

*Round 2 (security re-review, 2026-11-04).* The task copy follows no link: the folder is opened
component by component with `O_NOFOLLOW`, `.beads` must hold only regular files (64 MB at most;
`br`'s `.br_history/` is left behind), and `beads.db` is opened `SQLITE_OPEN_NOFOLLOW` with its
inode checked before and after the snapshot; anything else gives no copy, logged (round 3: also
over 2,000 entries). Loopback is denied as `(remote ip4 "localhost:*")`, which also covers the
Mac's own IPv4 addresses, and all IPv6 egress is denied (round 3: IPv4-mapped addresses passed
the older `ip` rule). git refuses bare repositories by discovery
(`safe.bareRepository=explicit`). No CLI's own file tool reads its login: grok denies its file
tools its home by absolute path, claude (`--restricted`), opencode (`external_directory`) and
codex (no in-process read tool) were measured refusing a decoy, and agy, whose tools have no
confining setting, is refused as a planning agent (`AgentSandbox.refusedAgents`,
`toolsReachLogin`) until it has one. Each CLI writes only a measured allow-list of its home:

| Agent | Writable (the CLI process only) |
|---|---|
| claude | `projects/<this repo>` (made before launch), never its `memory/` |
| codex | `tmp/`, `sessions/`, `thread-writer-locks/`, `shell_snapshots/` for new files only (every snapshot there at launch is protected: other sessions source them), `installation_id`, `session_index.jsonl(.lock)`, `history.jsonl`, each existing `*.sqlite` and its sidecars |
| grok | `logs/`, `sessions/`, `active_sessions.lock`, `agent_id`, `managed_config.lock`, each existing `*.db`/`*.sqlite` and its sidecars |
| opencode | data `log/`, `snapshot/`, `tool-output/`, `opencode.db` and sidecars; state `locks/`; its cache, never `cache/bin` |

A failed sign-in whose login the environment allow-list withheld (an API key, Bedrock or Vertex)
says so by name (`AgentLaunch.withheldLogins`, `FailureDiagnosis.explainingWithheldLogins`).

*Per adapter* (`AgentRuntime.paths`; measured 2026-11-03 with `sandbox-exec` probes and the
kernel's sandbox log on claude 2.1.318, codex-cli 0.166.0, agy, grok 1.0.30, opencode 1.18.34):

| Agent | Install (readable by all) | CLI-only reads | CLI-only writes | Never writable | Notes |
|---|---|---|---|---|---|
| claude | `~/.local/bin/claude` → `~/.local/share/claude/versions/` | config dir (`CLAUDE_CONFIG_DIR` or `~/.claude`, plus `~/.claude.json` for the built-in home), `~/Library/Keychains/login.keychain-db` (also to `/usr/bin/security`) | `<config>/projects` (made before launch) | — | login is the keychain (unreadable: "Not logged in"); `.claude.json`, plugin and cache writes are refused and it still answers and resumes; its own temp dir is `CLAUDE_CODE_TMPDIR`, else `/tmp/claude-<uid>` |
| codex | release `bin/` (`~/.codex/packages/standalone/releases/<v>/bin`) | `CODEX_HOME` | `CODEX_HOME` (sqlite state, logs, sessions, `auth.json` refresh) | `config.toml`, `hooks.json`, `AGENTS.md`, `rules/`, `skills/`, `plugins/`, `packages/` | its `-s` seatbelt cannot nest (`forbidden-sandbox-reinit`): the wrapper turns it into `danger-full-access` |
| gemini (agy) | `~/.local/bin/agy` (file only: `~/.local/bin` is a PATH folder) | `~/.gemini` | `~/.gemini` (login is `antigravity-cli/antigravity-oauth-token`) | `settings.json`, `GEMINI.md`, `commands/`, `policies/`, `config/`, `antigravity-cli/{settings.json,builtin/}` | needs a pty for its shell; write mode's `--sandbox` is dropped |
| grok | `~/.local/bin/grok` → `~/.grok/downloads/` | `GROK_HOME` | `GROK_HOME` | `config.toml`, `skills/`, `installed-plugins/`, `bin/`, `downloads/`, `bundled/`, `vendor/`, `memory/`, `memory-v2/` | `HOME` is `GROK_HOME`, so the sandbox's home comes from `getpwuid` |
| opencode | `~/.opencode/bin/` | `~/.config/opencode` | data (`XDG_DATA_HOME`/opencode), `~/.local/state/opencode`, `~/.cache/opencode` | — | its grep runs the ripgrep in `~/.cache/opencode/bin`, so that folder is readable by all |

*Threads get shells.* With reads confined by path, R1's patterns are no longer the boundary:
grok threads run `run_terminal_cmd` (`--allow Bash`), OpenCode threads `bash: allow`, and
`threadReadsFilesOnly` is false for all. `scripts/test-adapters.sh`'s `read.confined` row checks
each of the five CLIs' real profile with no tokens (the CLI starts; a shell in it reads the repo,
is refused a sentinel, `~/.ssh/config` and a write outside, writes its writable folder, and
reaches the API host, and `br list` reads the throwaway task database). The `escape.git`,
`escape.sockets`, `escape.credentials` and `escape.codexPatch` rows try the security review's
escapes from a shell in the same profile (`probe escape <agent>`). Cost: 11–18 ms per launch,
plus up to 0.8 s for a turn's first cold `git`. `escape.taskCopy`, `escape.loopback` and the full-tier
`escape.ownTool` (a decoy in the CLI's login folder, asked for through its own file tool) cover
round 2.

### Visual blocks (planning v2 P2a, `Sources/IntakeKit/Visuals/`, `Intake/Planning/Visuals/`)

A plan names a visual with a fenced block, ```` ```fd-visual id=<id> ```` and a caption line, so the
plan stays plain text. Each revision is a folder, `visuals/<id>/r<n>/`, with a `manifest.json`
that lists every file it serves (path, size, SHA-256); `visuals/<id>/block.json` names the
representations in filmstrip order and the ★ primary. Spec:
[planning v2](superpowers/specs/2026-10-31-flight-control-planning-v2-design.md) §7–§8, §10–§12,
and its errata (V-R1–V-R6).

*One writer per file, visuals:*

| File | Writer | What |
|---|---|---|
| `visuals/<id>/r<n>/…`, `visuals/<id>/block.json` | ThreadRunner | a revision, final once written (its manifest gains snapshot entries once, nothing else); the block's representations, primary, and alternates' reasons |
| `visuals/<id>/jobs.json`, `visuals/<id>/draft-<n>/`, `visuals/<id>/.lock`, `visuals/.state/rounds.cursor` | ThreadRunner | visual jobs (wave 2) and their drafts; the last checkpoint whose requests became jobs (an old `visuals/.state/approved.json` is no longer read) |
| `visual-snapshots/<id>/r<n>/` | app | snapshots `VisualRenderHost` drew, handed to ThreadRunner by `ThreadCommand.snapshots` |
| `checkpoints/<n>/visual-requests.json` | IntakeRunner | a round's visual requests and alternates, what it refused and which seats read sources only |
| `visuals/<id>/r<n>/pins.json` | ThreadRunner, from `ThreadCommand.pins` the app appends | a comp's canvas annotations on that revision; the one file of a final revision that changes, never in its manifest |
| `threads/comp-edits/<id>-<staging id>.json` (or `<id>-r<n>.json`) / `.failed` | ThreadRunner, from `ThreadCommand.compEdited`; the number is reserved on it under the visual's lock | a saved comp text edit waiting to become revision n, or why it did not |
| `checkpoints/<n>/visuals.json` | IntakeRunner | the block states the checkpoint saw (`CheckpointBlockStates`), so an old plan shows its visuals as they were |
| `docs/plans/<slug>/` in the user's repo | release (`RepoCommitter`) | the exported plan and its visuals, committed by path |

**Reading is bytes, never paths.** Everything reads `visuals/` through `VisualStoreReading`
(`DiskVisualStore`): only manifest-listed files, each opened `O_NOFOLLOW` one component at a
time, `fstat`-checked (a regular file, one link, the manifest's size, at most 10 MB), and read by
`pread` on that descriptor. The Mac editor's web view (`VisualSchemeHandler`, `fdvisual://`), the
phone's fetch (`intake.visualFetch` → `VisualFetch.serve`, off the main actor) and the release
export all go through it.

**Drawing.** On the Mac the block is a view laid over the block's hidden source lines, as tables
are (V-R1), with Mermaid 12.2.0 vendored and hash-checked (V-R5) in a web view that loads nothing
but `fdvisual://` (V-R2). On the phone the plan projection lists each block's primary, kinds,
alternates, states, sizes, aspect and files (`IntakeVisualProjection`), and the card fetches and
hash-checks them into a cache keyed by `(visual, revision, path)`, which never needs to expire
because a revision never changes. **The phone never shows a snapshot** (wave 2): a card runs the
revision live in a locked-down web view (`VisualWebConfig`: non-persistent store, the content rule
list, the CSP, `lockdownScript`) from a pool of four (`VisualLivePool`; off-screen cards give their
view back), and is a placeholder with its title and a spinner until then. A comp runs its exported
page; a diagram runs the Mac's own Mermaid page (`MermaidPageShell` and `MermaidLibrary`, in
FleetKit so both apps share them), which the phone's `VisualSchemeHandler` builds at
`fdvisual://<id>/r<n>/` from the cached `diagram.mmd`, with `mermaid.min.js` served at
`fdvisual://<id>/lib/` from the app bundle and hash-checked against its manifest on load. The
loader fetches only the files a page runs from (`VisualLoader.liveFiles`), never `snapshot@…png`.

**Rounds and release.** Encode reads a visuals catalogue and may cite visuals on new tasks
(`NewBead.visualRefs`); every change-set check refuses an id the plan does not have
(`knownVisuals`). Release writes every plan to `docs/plans/<slug>/` through
`PlanExporter` (pure) and `RepoCommitter`, which commits that folder only and refuses a folder with
uncommitted changes, then writes the tasks, each citing its visuals' exported folder.

**Comps (P2b).** Agents make none until the canvas's atomic stream (W2A-17): `AgentComps` marks
every `output = "canvas"` kind unavailable to agents, so what follows on making a comp is the
machinery behind that gate; human edits and comments work. A `comp.screen` or `comp.flow` revision is a canvas document (`CanvasCompFiles.isCanvas`): its folder holds
`canvas.ref.json` (`CanvasCompRef`, the `CanvasArtifact` keys), the checkpoint's static `export/` and the canvas's snapshots.
ThreadRunner would make one through `CanvasCompMaking` = `CanvasCompMaker` over `FlightdeckCanvasCLI`, the same `flightdeck` binary
calling `canvas create --intake/stream/apply/export-checkpoint/snapshot` over the control socket as the intake's runner; exit 69
is "open Flight Deck to make comps". On the Mac a comp block mounts `CanvasAttachmentView` read-only at its checkpoint (modes View,
✎ Edit text, Comment in the header; `CanvasCompHost` is the app's seam), and its pictures are the stored snapshots, or
`CanvasSnapshotter` over the stored export; a multi-screen flow has a storyboard strip. A saved edit is checkpoint `<id>-r<n+1>`
plus `ThreadCommand.compEdited`; ThreadRunner finalizes it (`CanvasCompRevision.finalizeHumanEdit`) as made by you, in the block
where its parent was. A comment sent from the canvas reaches the comp's thread through `IntakeCompInbox` (one log line per
`messageID`). Release copies the stored export, snapshots and `pins.json`; it never asks the canvas. When the CLI offers it
(`canvas --help` lists `--player`), the export also holds the canvas player (`player.html`, `player.js`, `document.json`) and
`canvas.ref.json` names it (`player`). When the detail says `comps`, the phone runs the player,
`<page>?size=<size>#<state>` (`<page>` is `checkpoint.json`'s recorded `player.entry`, else `player.html`, else `index.html`),
so the comp is interactive (its controls work, a `navigate` control changes the
screen); a revision without the player opens `export/<state>@<size>.html` live. The viewer admits exactly the player's frame:
an `about:srcdoc` subframe still in the page (`VisualWebConfig.decide`), and `frameRefusalScript`, in its own content world
so page script cannot tamper with it, removes every other frame shape before its load commits; the page-world lockdown closes
the script routes to a shadow root the refusal could not see. `frame-src` stays `'none'`, under which WebKit still draws srcdoc.

### Architecture blocks (plan architecture view, `Sources/FleetKit/Arch*.swift`, `Sources/IntakeKit/Arch/`)

A plan carries its code changes as one `fd-arch` fenced block: a hierarchical diff (packages, modules, symbols; marks
`+ - * >`; `params:`, `returns:`, `calls:`). Spec: `docs/superpowers/specs/2026-11-12-plan-architecture-view-design.md`.
`ArchOutline.parse` (FleetKit, Foundation only, so the Mac and the phone share it) never throws and returns the tree with each
entry's key, counts, a move's or type change's two sides and a function's signature with its parameter changes folded in.
`ArchOutline.visibility(Filter)` is the viewer's filter (text, mark chips, task scope) and `ArchOutline.ranges` the highlight.
`ArchBlock.blocks(in:)` finds the fences by the editor's fence rules (an unclosed one runs to the end). The viewer is `Sources/ArchView/` (below).

**Keys and refs.** A package key is its path (a move's new side); a module's is its path from the repo root, `<package>/<module path>`
under a package; a symbol is `<module>#<name>`, and a method in a type
`<module>#<Type>.<method>`. A created task's `archRefs` cite them; `ChangeSetValidator` keeps only keys `PlanArchKeys` (IntakeKit's
small copy of the key and fence rules, which cannot import FleetKit) finds in the plan, and `ArchOutlineCrossCheckTests` pins both
copies to the same keys. Encode and the change-set rounds list the keys (`RoundPrompts.archCatalogue`); every plan-writing round
carries `RoundPrompts.archBlockRules`. `TaskSet.Node.archRefs` is what the inspector reads, and `BeadWriter` writes a task's refs into its
`br` `agent_context` at `flight_deck.architecture` (`ArchReferences`), merged beside `flight_deck.execution`, so `br show` and a
claim print them to the agent working the task and the description stays the person's text.

**The viewer (`Sources/ArchView/`).** One SwiftUI folder compiled into both app targets (`project.yml`, as `ProviderKit`).
`ArchViewState` (FleetKit, tested in the logic lane) holds the filter, the open and closed overrides and the flat `rows`; `ArchViewModel`
wraps it with the task chips and the height it reports; `ArchOutlineView` draws it and `ArchRowText` styles a row (folded signature,
moves, type changes, highlights, a zero-width space after `/` and `.` for wrapping). `ArchPalette` resolves the system green and red per
appearance and applies `ArchTone` (brightness and saturation times 0.9, in HSB); `TaskChangeTone` is untouched. Filtering never re-parses.
- *Mac, inline.* `MarkdownStyler` gives a closed `fd-arch` fence the kind `.arch` and hides its lines like a visual's (`styleArch`,
  `.planArch`); `ArchBlockOverlay` lays an `NSHostingView<ArchOutlineView>` over the band (`VisualBlockOverlay.band(for:attribute:)`, refreshed
  by `visualBlocks.refresh()`). The viewer reports its height; the overlay restyles the plan once on the next run-loop turn so the hidden lines
  are as tall as the viewer. A block's model is keyed by its body and which twin it is. The caret in the block, or an unclosed fence, shows
  the source. Chips come from the newest task set (`ArchTaskChips`, `PlanSection.loadArchTasks`) and select through `TaskFocusModel`.
- *Mac, inspector.* `ArchInspectorSection` after the description, when the head plan has a block (`IntakeDetailView.archBody`).
- *Phone.* `WireIntakeDetail.arch` gates it (set by `IntakeDetailProjection`); `TimelineSegmenter.clamp(arch:)` makes `.arch(body:)`
  segments, drawn by `ArchBlockCard`. `WireIntakePlan.archTasks` (entry key to shown task ids) carries the chips, which select nothing.

### Starting a swarm over the control socket (`swarm.start`, `swarm.stop`, `swarm.options`)

`flightdeck swarm start P [--intake ID] [--cap N|auto] [--pool-cap POOL=N]…`, `swarm stop P` and `swarm options P [--intake ID]`
(`SwarmStartCommand.swift`). `swarm.start` is a `FleetCommand` (`project`, `token`, and optional `intake`, `cap`, `poolCaps`,
each absent on the wire when the CLI took the sheet's default); `swarm.stop` the same without options; `swarm.options` is a
`FleetRequest` answered with `WireSwarmOptions` (`SwarmControlWire.swift`). Local CLI only: the phone sends none of them, so no
capability flag is needed and an older Mac simply never sees the ops.

- *One path with the sheet.* `SwarmWireStarter` (`SwarmWireStart.swift`) builds the launch sheet's own `LaunchSheetModel` with no
  window, `load()`s it, sets `cap` / `poolCaps` only when given, and calls its `launch()`. So the sheet's defaults (cap auto,
  a local pool's cap = its slot count), its routing, its write-back of changed routing and its
  refusals are the sheet's. `LaunchSheetModel.capRange` (1...16) is the steppers' range and the `bad_option` bound. The sheet has
  no model option (a model belongs to one task's routing, its Override), so neither does the verb.
- *Auto agents at once* (`--cap auto`, the default; no `cap` on the wire). `SwarmAutoCap` (IntakeKit): for an intake, the largest
  count of not-dropped, not-closed released tasks sharing a `TaskSet` wave (`IntakeService.launchPlan` reads the set, once); for
  every ready task, the ready routable rows the sheet lists; clamped to 1...16. A given `--cap N` is manual. The record keeps
  the resolved number in `cap` and `autoCap: true` (`decodeIfPresent`, so older `swarms.json` loads as manual): a release
  that widens the swarm (`SwarmWireStarter.staffRelease` to `SwarmController.admit`) raises an auto swarm's cap to the new
  widest wave, never lowers it, and leaves a manual one. `WireSwarmOptions.defaultCap` is the resolved number and `autoCap`
  says it is auto (absent from an older Mac: false), which `swarm options` prints as `auto (N)`. The phone has no launch UI.
  ETAs of work not launched yet (the review bar, the phone's review) simulate at the same auto cap (`ETAResult.cap`).
- *Refusals* (`err` code, the CLI prints a sentence unless `--json`): `unknown_project`, `no_flight_control` (checked in
  `FleetService` as `intake.create` does), `unknown_intake` (unknown, or another project's), `not_released`, `bad_option`,
  `already_running` (a swarm that is not stopped, paused included), `not_ready`, `tasks_unreadable`, `no_tasks` (nothing routes),
  `launch_failed`; `swarm.stop`: `no_swarm`. Stopping is idempotent by state.
- *Idempotency.* The starter remembers the last 16 tokens that launched a swarm; a resend acks without a second swarm, even after
  the first has stopped. A refusal does not burn its token. The reply comes once the swarm has started, as `intake.release`'s does.
- *Scope.* `swarm.start` / `swarm.stop` are `ControlScope` writes of the project (`.full` or a human shell only, never a runner);
  `swarm.options` only reads.

### Per-intake swarms on the wire (`project.swarms`, swarm ids, `swarm.why`, `executionStates`)

Flight Control parallel intakes (phase 1) runs one swarm per released intake, plus at most one Run Ready Tasks swarm with no
intake, so the wire names swarms one by one. Every new field is optional, and an older peer keeps what it had.

- *`project.swarms`* (`FleetEvent.projectSwarms`, `WireProject.swarms`): every live swarm in the project, oldest first, as a
  list (`[]`: none). Each `WireSwarm` carries its optional `id`, `intake` (nil for Run Ready Tasks) and `lane`. The event goes only
  to a peer that claims the `swarms` capability. Every change is followed by the legacy `project.swarm` (gated on `swarm`), which
  is the list summed into one swarm, for an older phone.
- *Swarm ids on `swarm.pause` / `swarm.resume` / `swarm.stop`.* Each takes an optional `swarm` (a `WireSwarm.id`; `no_swarm` when
  it is not in that project). With no `swarm`, absent on the wire, the op acts on every live swarm in the project, which is all an
  older phone can send. The phone names a swarm only when its card has an id.
- *`swarm.why`* (`FleetRequest.swarmWhy`, `{project, task}`, reply `WireSwarmWhy`): the reconciler's one line on why a task is or
  is not being worked on (`TaskWhy.line`), the intake that owns it and that intake's live swarm, each nil when there is none.
  Refusals: `unknown_project`, `no_flight_control`. It is a newer op: a Mac from before it drops the socket on it.
  `flightdeck swarm why P TASK` sends it.
- *`executionStates`.* The intake `execution` values `starting`, `unstaffed`, `stalled` and `waitingOnYou` are new; an older phone
  draws a value it does not know as a quiet "done" checkmark. `FleetService.adapted` rewrites every frame that carries one (the
  intake list in events, snapshots and `projectAdded`, and the intake detail, review and tasks replies) for a peer without the
  `executionStates` capability: `blocked` for Unstaffed, Stalled and Waiting on you, `executing` for Starting. `waiting` (Waiting
  on gate) keeps its raw value. The phone and the CLI's intake and swarm verbs claim it.
- *Landings.* `WireSwarm.landing` (`WireLanding`, `LandingWire.swift`) has the sentence to show, its wave, since when, and
  whether it needs the person. The intake `execution` value `landing` has a capability of its own, `landingState`, because
  phones that claim `executionStates` shipped before it. Without it a peer reads `executing`, or `blocked` when the summary's
  `landingNeedsYou` is true. `landing.request` (`status`, `log`, `retry` and the Integrator's four answers) is local only: a
  phone gets `out_of_scope`. `retry` obeys both agent-scope settings. The four answers pass the scope check for every tab,
  because only the landing service knows which tab is the project's Integrator; it refuses the rest.

### Blocked swarm tasks (`BlockerForm`, `SwarmService.blockers(project:)`, `BlockedSection`)

A swarm agent that cannot go on writes one `BLOCKED: <reason>` line and stops (`TaskPrompt`). When a person can unblock it
with answers, it puts an `fd-blocked` fence right after that line: JSON `{"fields":[{id, label, kind, options}]}` with kinds
`choice` (radio buttons), `multi` (checkboxes), `check` (one checkbox), `text` and `longText`. `BlockerForm.parse` drops
fields it cannot show (no label, unknown kind, a choice with fewer than two options) and caps a form at 12 fields of 10 options.
The prompt tells agents never to ask for a secret value as a field.

- `AgentOutputScan` emits `.blocked(text)` then `.blockerForm(form)` from the same assistant text; `SwarmService.recordSignals`
  keeps them per session in `SessionSignals`, a new `.blocked` dropping the old form.
- A block ends when the tab starts a new turn (`SessionStore`'s status writer calls `SwarmService.agentActivityChanged` on
  every activity edge after its first commit; an edge to idle publishes so the card appears), when the agent writes words with
  no `BLOCKED:` line (`.spoke`), or when a reply is sent.
- The transcript watchers start at a file's end, so after a relaunch the service reads the last 512 KB of each swarm agent's
  transcript once (`seedBlock`, off the main actor) and takes the block the agent's last assistant text declares
  (`AgentOutputScan.lastBlock`; nil if a person's prompt follows it). It reads only while the agent is idle, retries when the
  transcript was not known yet, and `blockEpoch` stops a read that lands after a live change or a new turn from writing over it.
- `blockers(project:)` returns task id → `TaskBlocker` for agents that hold a task, have an open tab, said BLOCKED: and sit idle.
  `IntakeDetailView` (released intakes) re-reads it on the service's `revision`, marks the task set
  (`TaskSet.markingAgentBlocked`, by `Node.taskID`; never a done task) and hands `TaskInspector` a `BlockedTaskContext`.
- Cards: a red "Blocked" badge and red status dot on the graph, board and outline; "blocked" on the graph card's line. The
  dependency-wait status keeps its orange "blocked".
- The inspector's Blocked section shows the agent's line, the fields, a free-text note ("Reply" when there is no form), Open
  Tab and Send (⌘↩). Send types `BlockerReply.text` into the agent's tab through `submitPrompt`; an unanswered field reads
  "(no answer)", so a skipped question is never read as a no.

- A blocked agent keeps its task, tab and account, and fills no slot: each tick sets `SwarmAgentRecord.waitsOnPerson`
  (`SwarmService.waitsOnPerson`), and `fillsSlot` counts against the swarm's cap and its pools' caps. `activeCount` still counts
  it, so a swarm with a blocked agent has not finished. At most `cap` blocked agents free their slots (`slotsUsed`). Once answered it may put the swarm over its cap; nothing new starts
  until it is under again. In a local pool its lease still holds one of the pool's own places. A `BLOCKED: need …` line releases the task instead (`releaseForNeed`).

### Agents that wait for other work (`WorkWait`, `BlockedAgentWaker`)

An agent stops in one of two ways, and `TaskPrompt` tells it which to use:

| Line | Waits for | Shown as | Woken by |
|---|---|---|---|
| `BLOCKED: …` | a person | Blocked card, alert, "N waiting on you" | the person's reply; a task its own task depends on closing |
| `WAITING: <task id>: …` | another agent or task | "N waiting for other work", and no card or alert | a task it names, or one its task depends on, closing; "look again" |

Before it writes `WAITING:`, the prompt has the agent settle the wait itself: `br show` names the other
agent's tab, `flightdeck peer ask` asks a question, and `flightdeck peer send` asks to be told when work lands.

- `SessionSignals.blocked` holds either line; `isForWork` says which. A message with both is a block. Both end the
  same way, free the slot, and stop the lease's clocks.
- `BlockedAgentWaker` looks once a minute at each stopped agent that holds a task, in every swarm not stopped.
  It reads `br list --all` once a project and `br show` once an agent, and nothing when no agent has stopped.
- In a project with branch lanes, closed is not enough: a task that an agent on another branch closed counts as
  still open for a lane agent until its code is in that agent's checkout (`LaneVisibility.absent`), or git cannot say.
  A project with no lane asks git nothing.
- A dependency that was closed all along is no news: only one seen open first wakes the agent. A task named in a
  `WAITING:` line counts even if it is closed at the first look, since it may have landed while the agent wrote.
- "Look again" comes after 15 and 30 minutes, then 1, 2 and 4 hours. It starts afresh when something lands. It never
  lights the display to thaw a frozen tab; a wake for work that landed may.
- A wake counts as given only when the agent starts a turn. One with no turn after 20 minutes is typed again.
- The wait is saved in `SwarmAgentRecord.workWait`, so what lands while the app is down is seen at the next launch.
- A check command an agent names is never run by Flight Deck. The agent runs it, under its own permissions.

### Quitting the app and swarms (`SwarmStore.restore`)

Quitting never pauses or stops a swarm. Each comes back in the state it was saved in, and its agents work on in
their tabs meanwhile. A running swarm starts no *new* work until its cut-off claims are settled and the reconciler's
first pass has said which intake owns what (`SwarmController.Dependencies.mayStart`,
`SwarmService.releaseRestored`); it is not shown, or logged, as paused for that. A swarm that paused itself on purpose,
over its lane or its landing, comes back paused with its banner; only the banner of the older restart pause
(`SwarmStore.restartBanner`) turns back into running. A restored lane swarm makes its worktree once that first pass
is done, and reads what is in it on the pass after.

### Launches that fail (`SwarmController`, `FlywheelProcessRunner`)

- *Every `br` and `git` call that a swarm makes has a time limit* (`SystemFlywheelProcessRunner.timeout`, 60 s). The caller gets
  `FlywheelCommandTimedOut` at once, and the child is terminated, then killed. Nothing waits for a killed child's output to end,
  and no Swift task thread is blocked meanwhile. Before this a hung call froze its swarm: `tick()` awaits each one.
- *A claim that failed may have landed.* The task's status is read: held by the agent, it is used; unreadable, the agent keeps
  `pendingClaim` and each tick asks again (`unreconciled`).
- *A prompt that was typed may not have arrived.* `turnSeen` is set when the agent is seen starting a turn (its activity edge, a
  tick that finds it working, or a transcript written since the prompt). With none after `SwarmTiming.lostPromptAfter` (5 min) an
  idle agent's task goes back to open, and the agent is marked "never started" and never reused. Only an agent with a status
  registry (claude) can be found lost; any doubt leaves the task where it is. The failure count resets at `turnSeen`, not when
  the prompt is typed, so three lost in a row pause the swarm.
- *A task can end while its agent still counts as starting*, or while `br` does not answer. The Observe watcher reports the
  in-progress tasks only when `br` was written to, so `SwarmService` keeps each project's last report (`InProgressReport`), and
  each tick asks `br show` about a working agent's task that it lacks (`freeEndedTasks`). A task that `br` confirms is added to
  it. The pass ends at the first read with no answer, and the next one begins with the agent after that. The report is stored
  before anything is awaited, because an older one can be handled last.
- *A swarm that paused itself tries again* after 5, 15, 30, then every 60 minutes (`launchRetry`, saved with the swarm): one
  launch at a time until an agent starts work. One more failure pauses it for longer. The banner says when it tries next. A
  hand pause or resume ends the retrying. After a relaunch it waits for the reconciler's first pass. Only an agent the trial launched ends
  it (`freshSince`), and only such a tab, stuck, is closed; the three that caused the pause stay open.

### Flight Control locks (`Sources/IntakeKit/FlightControl/Locks/` and `Hooks/`, `Sources/FlightDeck/FlightControl/Locks/`)

A swarm's agents share one checkout. Flight Deck's file locks keep two of them out of one file, and
its leases return the task of an agent that stopped. They replace Agent Mail. Spec:
[parallel intakes §4](superpowers/specs/2026-12-06-flight-control-parallel-intakes-design.md), "Amended 2026-12-07".

**The table.** `LockTable` (pure) has one entry for each tab and resource: a path from the top of the
checkout, a glob, or a token such as `stack:db`, held `exclusive` or `shared`. `LockService` is its
only writer and answers from memory. `LockStore` saves one JSON file per project in `locks/`, beside
`swarms.json`.
- **A file's lock belongs to the lane whose checkout the file is in** (`LaneRoot`), whoever asks: one path in
  two checkouts is two files, and git is read in each. A token is one thing in all of them. A request that
  names files in two checkouts gets all of them or none.
- Only one app instance may write (an `flock`). Another answers `unmanaged` and tries again every 20 s,
  so just after an app swap edits can go unlocked for up to 20 s.
- Never locked: a path outside the project's main checkout and its live lanes (any other worktree,
  `_landing` included), anything in `.git`
  or a nested repository, and `LockExemptions`: `.beads`, dependency lockfiles, generated Xcode
  projects, and globs from `git config --add flightdeck.lockExempt '<glob>'`.
- `flightdeck lock list|why|add|release|wait` and the two hooks below send `lock.request`
  (`LockWire.swift`). It is local only; a phone gets `out_of_scope`.

**Who is managed.** Only a tab that holds a task in a swarm that is not stopped takes edit locks
(`SessionStore.lockClaim`). A lock held for the caller's own task moves to the caller.
- Any other agent of that swarm, once it has been prompted, can lock nothing but is still refused a file
  another agent holds, until the swarm stops (`SwarmService.formerAgent`). It finished its task, or lost
  it, and may go on editing.
- Any other caller, an invalid one included, is answered `unmanaged` and goes ahead. Any other tab in a
  Flight Control project may still `lock add`.
- A command run by the shared Codex process acts for the one tab pinned to its thread, or for nobody
  (`FleetService.lockCaller`). The token that process carries may be another tab's.

**How a lock ends:**

| What ended | When the lock goes |
|---|---|
| The file was committed | After two clean `git status` readings at least 5 s apart, because a stash makes every file look clean for a moment. The file must also have been seen dirty since its last edit, or that edit be 120 s old: the hook runs *before* the file changes |
| The task closed, was reopened or returned, or was taken over | As soon as the swarm sees it. A take-over frees only the old agent's locks: the new holder may have its own |
| The tab closed | After 120 s |
| The tab holds no task and is not working | After an hour |
| `lock release`, or Turn Off | At once |

- Each project with locks is swept every 20 s. Before any refusal the app also checks the files in the
  way, for at most 1 s. Always `git --no-optional-locks`, so it never takes `index.lock` from an agent.
- A commit does not free a lock added by hand. When git cannot be read, nothing is freed. If the read of
  several files fails, each is read alone, so that one bad file keeps only its own lock.
- `CheckoutGit` runs git with the login shell's PATH, because `git status` may have to run a file's Git
  LFS filter.
- A hand-off carries the locks to the new agent. Stopping a swarm keeps them. An agent reused for a new
  task first loses whatever it still holds.
- Re-entrancy: after any `await`, `LockService` reads the claim, the table and the blockers again, and
  applies an answer only to the very lock it was asked about.

**A landing's hold** (`LandingHold`) is in the same table: the files that a branch is about to change on main.
It stops a new edit of one in the main checkout, and nothing else. An agent that has the file already goes on
and commits it. The guard knows no holds, so a landing never refuses a commit: it waits for that very one. A
`lock wait` for a landing that waits for the caller is refused, as any circle is. There is one other thing the
guard refuses in main's checkout, and it is not a hold: a commit by an agent of a swarm of the files that a landing
left half written (`LandingBook.moving`, "Lanes and landing"), until they are as main has them. It is checked
before the check for files that another agent holds.

**The edit hook.** Before an edit, the agent's own hook runs `scripts/lock-edit.sh`, which runs
`flightdeck lock edit-hook` (`LockHookEntry`, `EditHook`). Free: the lock is taken and the edit goes on.
Held: the edit is refused.

| Agent | Where the hook is |
|---|---|
| Claude | the plugin's `hooks.json`, a second `PreToolUse` group |
| Codex | the thread's `config`, for `apply_patch`, only in a Flight Control tab. The tab is found by the thread in the payload, because all tabs share one process. Its agents are not reused for a second task: a new conversation has no hook |
| Grok | `$GROK_HOME/hooks/flightdeck.json` |
| Gemini (agy) | the orientation plugin |
| OpenCode | none, and the guard lets its commits through (FOLLOWUPS.md) |

- It fails open. Only a clear "held" refuses. No answer in 2 s allows the edit, and for the next 30 s no
  edit waits (`locks/edit-hook-slow`). No app, or a sandbox that blocks the socket, allows it too.
- **The refusal's first words are a contract.** `lock-edit.sh` passes on only what it knows to be a
  refusal: for Codex, text starting `Flight Deck: `; for the rest, JSON starting exactly as
  `EditHook.deny` writes it. Change one without the other and the hook silently stops refusing.
- `LockText` is what a refused agent reads: who holds the file, and four ways forward. None is a way
  around. The holder is asked with `flightdeck peer send '<its session id>'`, because its tab need not be
  titled with its name; a holder whose tab is closed is only waited for. The path is given as `:/path`,
  from the top of the checkout, because the agent may be in a subfolder.
- `lock wait` polls every 2 s for 90 s by default (1 to 540). It exits 3 when the wait would never
  end, because the holder is waiting on the caller (`LockWaits`).
- A refused edit, commit or `lock wait` marks the agent's row Contested while the lock that stopped it
  stays. The mark also goes when the agent locks any file, may commit the refused one, changes task, or
  has not tried for 10 minutes. After a refused commit, any commit it may make clears it: the file was
  probably staged by mistake.
- Observe's rows are the tabs with a Flight Control name, the user's own included, and its files are the
  lock table. A lock change redraws them at most every 2 s and runs no `br` (`FlywheelWatcher`).

**The guard** is the backstop: a pre-commit script that runs `flightdeck lock check --staged`. It
takes no lock, and refuses a managed agent's commit of a file another agent holds. A hand-run tab's
commit of one is allowed and logged. A commit is judged in the lane it is made in; in a checkout that is no
lane's, `_landing` included, it is allowed. Outside a Flight Deck tab the guard does nothing. In a merge, only paths
unlike every parent count. **Exit status 1 refuses; every other status allows,** so an old or broken
CLI cannot stop commits.

| The app does not answer | The commit |
|---|---|
| A tab a swarm opened (`FLIGHT_DECK_SWARM=1`), in the main checkout or a live lane of a project where an agent of a live swarm last held a task (`locks/live-checkouts`) | Retried for up to 20 s, to ride out a swap, then refused |
| Any other tab, and any Codex command (`CODEX_THREAD_ID` is set): its shared process can carry a swarm tab's marker | Allowed |
| A sandbox blocks the socket | Allowed at once: asking again would never work |

**Leases** (`AgentLeasePolicy`, pure; `LeaseKeeper`, every 20 s; `leases.json`). Each working agent
with a task has clocks, in seconds counted only while the app runs. One step counts at most 60 s and
the first 120 s after launch count nothing, so a restart or a sleeping Mac expires nobody. Any
transcript growth resets them, except the failing clock. The first match wins:

| The agent | What happens |
|---|---|
| Said BLOCKED or WAITING and its process has not ended, or is being handed off | Nothing is counted |
| Its process ended | Its task returns after 120 s, with no alert or Stalled before that |
| Is at a dialog | Stalled, with an alert, after 30 min on a clock of its own |
| Is out of usage | Stalled, with no alert, until the limit resets; live while mid-turn |
| Has requests that keep failing | Stalled after 10 min, alert at 30. Never nudged: the API-error retry ladder types at it, and is on for an agent with a task whatever the preference says (`SessionStore.mayRetry`) |
| Is working (mid-turn, or with subagents or background work) | Stalled, with an alert, after 60 min with no output |
| Is silent | Nudged at 15 min, at most 3 times a claim; Stalled, with an alert, at 30 min; its task returns at 60, unless Flight Deck cannot read what it writes |

- **Only the second row and the last take a task,** and silence takes it only if a nudge was really
  delivered at least 2,700 counted seconds earlier in the same spell, or all three were in earlier
  spells. A nudge waiting to be typed is not delivered. Seconds when the agent cannot be reached do
  not count toward the 2,700.
- **Silence takes nothing from an agent whose words cannot be read** (agy, and any with no transcript): it
  may have said BLOCKED. It shows Stalled, and keeps its task.
- "Process ended" is a real check (`AgentProcessWatch`), never just a missing status: only a bare shell
  is left in the tab's own terminal. For Codex and OpenCode, whose turns run in a shared server, no
  process of theirs may be left on the Mac either.
- `SwarmController.reclaim` returns a task only if `br` still shows it in progress under that agent and
  a fresh reading agrees. The tab stays open, and the agent is not reused. A comment on the task lists
  the files it had locked, which may hold uncommitted work.
- The agent is told its task was returned, but no tab is woken for it. The notice waits until the tab is
  awake and idle. It is tried at most three times, and dropped if the tab closes or changes
  conversation, or the swarm stops.
- A closed tab is not the lease's: the swarm's sweep returns its task at once.

**A task that two agents lost goes on hold** (`TaskReturns`): a third would most likely go the same way.
Counted: a task returned by the lease, one whose agent's tab closed, and a prompt that was never taken or
never started on. That last may be its config's fault, so it counts only once another agent on the config
starts or finishes a task, and not at all if the swarm pauses over that config. A person or a release
taking the task back is not counted. One notification names the task. While the swarm runs
and the task is ready, its intake reads Stalled, and the swarm's header names it too.
- A change to the task in `br` lifts the hold. So does a person's Resume of a paused or draining swarm, and
  a swarm stopped and started again.
- A relaunch of the app does not, nor the app's own resume after one.

**A task that cannot be claimed** (`ClaimFailure`) is skipped for 60 s, doubling to 10 min, so that it
does not keep a slot. It is tried at once if `br` shows that the task changed. On a retry the agent is
woken and cleared only after the claim has worked. If nothing else is being worked on, the intake reads
Stalled, and alerts once the claim has failed twice; the swarm's header names the task.

**Hook layouts.** `HookPlan` (pure) decides from what `RepoHooks.facts()` read; `RepoHooks.apply` carries
it out. Every file is replaced by rename, in an order in which every hook still runs after each step.
A file that changed since the plan stops it. A repository that must not be changed gives a plan with
a `refusal`, which `apply` throws.

| Layout | When | What |
|---|---|---|
| In place | `core.hooksPath` is unset, the hooks folder is the repository's own and untracked, and `pre-commit` is Flight Deck's, exactly Agent Mail's, or absent | `pre-commit` is Flight Deck's runner: each script in `hooks.d/pre-commit`, the guard among them, then `pre-commit.orig` |
| Dispatched | Everywhere else | `core.hooksPath` points at `.git/flight-deck-hooks`, whose scripts pass every hook through to the repository's own folder, with the guard first at pre-commit. `original` there keeps the old value for Remove |

- A user's own `pre-commit` is never renamed: it may read its own name, or run `.orig` itself.
- A dispatcher is written for every standard client hook, and for any other executable in the folder
  whose name has no dot.
- The task sync hook goes in only in place. A dispatched project is set up without it.
- A changed file is copied first: to `.git/flight-deck-hooks-backup` by Enable, Set Up and Remove. No
  copy is made of `.git/config`, which can hold a password; only what `core.hooksPath` was is recorded.
- Worktrees share hooks, so `HookTurns` lets one change at a time into a repository, the cutover's
  included, and Remove keeps hooks that another project still uses.

**Nothing is installed where that could silence a hook.** The plan is refused, with the reason, if:
- a script that runs today would not run afterwards. `CutoverPlan` works that out from the files, apart
  from the planner; or
- the project would be dispatched, and a config file that git reads only on a condition (`includeIf`)
  sets `core.hooksPath`, or cannot be read for certain. Flight Deck's would replace it everywhere; or
- this would be the repository's first `core.hooksPath`, and the user's login shell sees another value
  than the app does, or does not answer in 5 s (`HooksPathQuestion`).

**What the user changes later stays changed.** Installing writes `.git/flight-deck-installed`. Where that
file is, a launch does only upkeep (`HookMode.upkeep`), and does not put back what was deleted, edited or
turned off. Turning Flight Control off and on installs again, except over a runner the user edited, which
must be deleted first. Upkeep:
- takes out Agent Mail's hooks, if an older Flight Deck put them back;
- replaces a script of Flight Deck's whose text is one that it shipped (`ShippedScripts`, by digest). An
  edited one is left, and reported once. **When a script's text changes, add its digest. Never remove one**;
- mends Flight Deck's own paths after the repository is moved or copied. If its scripts name another
  hooks folder than git does now, it rewrites them only when that folder is surely gone and the right one
  is known. Otherwise it changes nothing there and marks the project, because git's config may have been
  misread, and a secret scan that runs must go on running.

**The cutover** (`HookCutover`) moves each enabled project from Agent Mail's hooks to these. It runs 30 s
after every launch of a Release build, and looks at every project that is on: one not done yet is done,
and one that is gets upkeep. Debug builds, tests, reset launches and a launch with another state folder
never run it.
- It never runs `am`. The one tracked file it changes is a hook that is exactly Agent Mail's runner, which
  it restores from git.
- **Files,** in `am-cutover/` in the state folder: `state.json` (what is done), `backup/<n>/`, and
  `report.txt`, which says what is about to change before anything does, and then how it went. What could
  not be done is reported, and tried again at the next launch.
- **On screen.** A project gets an orange triangle on its sidebar row, with the reason, while git runs no
  hooks there, does not run the project's own, or may run them from the wrong folder, while a
  pass-through script in Flight Deck's folder was overwritten or is missing, or while commits are not
  guarded. Each problem is also shown once as a notification, when Flight Deck is not in front.
  A marked project is looked at again every 30 s for 10 minutes, then every 5, and when the app comes to
  the front.
- **The brake.** If two launches in a row die while at this work, later ones leave all hooks alone and say
  so, until `am-cutover/attempts` is deleted. Quitting does not count.
- **The off switch:** `defaults write dev.flightdeck.FlightDeck FlightDeckHookCutover -bool NO`.
- **The notice.** Agents that hold a task at the first move are told once to stop using Agent Mail. One
  that cannot be told now (frozen, blocked, or in a paused swarm) is told at a later launch.

**The dry run,** `flightdeck lock cutover --dry-run [PATH…]`, changes nothing and needs no app. It reads
git's config as the app will. Before the first launch on the Mac with projects A to E, run it with the CLI
of the very build that will launch. If any check fails, use the off switch first:
1. A shows `restore … from git`, and the secret scan under "Keeps running".
2. C shows Git LFS under "Keeps running".
3. B to E have no `set core.hooksPath` line.
4. No project shows a WARNING, "Will NOT be changed", or `leave …/50-agent-mail.py`.
5. The output is the same under `env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin`.

During that launch a commit or push may be refused once. Trying again works. The output names private
projects, so keep it out of the repository.

### Lanes and landing (`Sources/IntakeKit/FlightControl/Lanes/` and `Landing/`, `Sources/FlightDeck/FlightControl/Lanes/` and `Landing/`)

A project's first swarm works in the main checkout. One that starts while another is live works on a
branch of its own in a worktree of its own (a *lane*), and Flight Deck brings each finished wave to main
through the project's tests. "Lane" is for code and logs: a person reads "branch". A project with one
live intake pays nothing for this: no git call, no new file. Spec:
[parallel intakes §2 and §3](superpowers/specs/2026-12-06-flight-control-parallel-intakes-design.md), "Amended 2026-12-15".

**The settings** (`LaneSettings`) are `<project>/.flightdeck/lanes.json`:

| Key | What |
|---|---|
| `copy` | Ignored paths or globs to copy into each new worktree |
| `setup` | A command that runs once in each new worktree. Optional |
| `gate` | The test command that decides whether a branch may land. Empty means not set up |
| `failurePattern` | A regular expression. Group 1 of each log line that matches names one failed test |
| `stack`, `stackName` | `shared` (one stack, used in turns through the lock `stack:<name>`) or `perLane` |
| `main` | The branch that lanes are cut from and land on |

- **The two commands run only after the user approved their exact text on this Mac.** Anyone who can
  commit can change the file. So the digest of the approved text is in the user's own preferences
  (`ProjectSettings.laneCommandsApproved`), and a changed command asks again. `LaneReadiness` is `.ready`
  only then. Until it is, a second intake shares main, and its record says why (`laneNote`).
  The digest (`LaneSettings.commandDigest`) covers `setup`, `gate`, `failurePattern` and `main`, each as the file
  has it, nothing derived: the pattern decides whether a red branch is let through (a group that is the same text
  for every failure turns a branch's failure into one that main has too), and `main` decides where branches are cut
  and land. The review shows both beside the commands. A change of any of the four withdraws the approval, also
  while a landing runs (the run stops with "the setup, the test command, the failure pattern or the branch that Landing updates changed and wait for your approval").
  `copy` runs nothing and is not in it.
- `LaneProposal` suggests what to copy and the test command, from what git ignores and what the project
  tracks. The person sees and changes it in Settings → Flight Control → Routing, in the section "Parallel
  intakes in <project>" (`LaneSetupModel`, `LaneSettingsSection`). The review shows the exact commands, and
  what the person approves is what was on the screen: a file that changed meanwhile is shown again.
- **Only an approved `main` is acted on.** While the settings wait for approval (`.needsApproval`), `mainBranch(of:)`
  answers `.unapproved` for every caller: nothing is cut from the branch, merged from it into a lane, compared with it
  or noted as landed on it, and no lane is retired because of it (`hasUnlandedWork` stays true). The landing of a lane
  stops with the approval text (`until: .settings`) and goes on by itself once the settings are `.ready`, also when the
  old text is restored. **The same for settings that are gone** (`lanes.json` deleted, or `gate` empty: `.notSetUp`): git's
  default branch is not what was approved either, so `mainBranch(of:)` answers `.unapproved` with a sentence that says the
  project's settings are gone or have no test command and what to do. A lane exists only in a project that was set up, and no
  lane is cut in that state, so a project without lanes never asks. A lane of a project whose file was removed on purpose is
  not retired until the project is set up again; stopping its swarm and removing its worktree by hand stay possible. Main is
  merged into a lane by its full name `refs/heads/<main>` (and landed and compared the same way), since git takes a tag
  of the same name first for a bare one.
- `LaneKeeper.mainBranch(of:)` is the one answer to which branch is main. A `main` that does not exist is
  an error, and no other branch takes its place: a lane would land there. With none set it is the branch
  `origin/HEAD` names, then `main`, then `master`, then what the main checkout is on.

**Setting up, stopping and approving** (`LaneSetupModel.State`). The section's header is one of these:

| Header | Meaning | Button |
|---|---|---|
| Not set up | No file, or no test command. A second intake shares main | Set Up… |
| Needs your approval, or Changed since you approved it | The file is there and its commands are not approved as they are | Review… |
| Ready | New intakes get a branch | Edit… |
| Not used | The person stopped using branches. New intakes share main | Use Again… |
| Not used (own worktrees) | The project's agents use worktrees of their own, below. New intakes share main | Set Up Anyway… |
| Changed since you approved it, for the branches that exist | After a stop, the commands changed while a branch still lands | Review… |
| The settings file cannot be used | `lanes.json` is invalid. Flight Deck does not write over it | Show File |

- **Stop Using Branches** is beside the fields while the state is Ready. It moves the approval from
  `laneCommandsApproved` to `laneCommandsFinishing` and keeps `lanes.json`. No new intake gets a branch. An intake that
  has one, or is getting one, keeps working and landing: its landings still run the approved commands. Use Again
  approves for new intakes too.
- **An approval that counts for the existing branches only** is `laneCommandsFinishing`. `SessionStore.laneReadiness`
  answers `.ready` on it when the commands in the file changed, but only while the project still keeps a branch
  (`keepsLane`). `laneReadiness(_:forNewBranch: true)` never does: `LaneKeeper` asks that one before it cuts a branch,
  so no new intake gets a branch on it. After a stop, a changed command shows "Changed since you approved it", and
  approving it covers the existing branches only. With no branch left it is of no use, and the header reads Not used.
- **Set Up Anyway** is for a project whose agents use worktrees of their own. It opens the same review. An approval
  saves `lanesBesideWorktrees`, unless git has said that the agents use no worktrees of their own, and from then on
  the detection no longer holds the project back. It is saved also while git has not answered, because nothing on
  the screen said that new intakes share main.
- **Withdraw Approval** shows under the header while the person approved commands before the agents had worktrees
  of their own, and that approval no longer serves a new intake (`hasOlderApproval`). It takes the approval back as
  Stop Using Branches does, so that it does not serve again the day the agents stop using their worktrees. Branches
  that exist keep theirs.

**Choosing a lane** (`LaneKeeper.choose`), when a swarm is launched. The first that applies:

| Case | Where it works |
|---|---|
| Its intake's last swarm had a lane that is not removed | That lane, with its commits. A deleted folder is made again from the branch |
| No other swarm is live, or it runs no intake | The main checkout |
| Its intake's last swarm has agents with open tasks in the main checkout | There, with their edits |
| The person stopped using branches in the project | The main checkout, noted "separate branches are turned off" |
| The project's agents use worktrees of their own, and the person did not set up branches anyway | The main checkout, noted "this project's agents already use their own worktrees" |
| The project is set up for *new* branches (`laneReadiness(_:forNewBranch: true)` is `.ready`) | A new lane |
| Otherwise | The main checkout, with the note: not set up, commands wait for approval, or the settings cannot be used |

A live swarm is one in any state but `stopped`. A lane never changes. It is saved with the launch
(`SwarmRecord.lane`, `laneIndex`), so two swarms started together cannot get the same one. A swarm that started on
main stays there while it runs. Once the project has branches, its card says so ("it started before separate
branches were set up", `LaneKeeper.isSetUp`), and for the own-worktrees note only when the person chose branches
anyway: an approval from long before says nothing about that swarm.

**Projects whose agents use their own worktrees** (`OwnWorktrees`, `OwnWorktreesLook`, `OwnWorktreesWatch`). Such a
project already has a way to keep intakes apart, and a branch of Flight Deck's would go round the merge that its agents
do themselves. So a second intake shares main there, until the person sets up branches anyway. The rule:
- At least two worktrees of the repository, not counting the main checkout or Flight Deck's own (a branch `fc/…`, or a
  folder in a `.fc` folder, so `<repo>.fc/` worktrees never count as the agents' own), whose newest commit is less than
  7 days old, and each of which names a different task of the project.
- A worktree names a task when its folder name or its branch name holds a task's whole id: not part of a longer word,
  and not followed by `.` and a digit (a part of a task). Only the end of an id does not count. The ids are those in
  `.beads/issues.jsonl`.
- The age is that of the commit, never of a file: git's own housekeeping touches the files of every worktree at once.
- The answer is looked up only when somebody asks (the launch sheet, a release, the settings), at most every ten
  minutes for a project, and nobody waits more than 5 seconds for git. While git does not say, the answer is "no": a
  project that is not recognised is offered branches, which a person must approve anyway. A wrong "yes" costs one click
  (Set Up Anyway).
- Where it applies, the agents' prompt says that Flight Deck's file locks cover the main checkout only, and to follow
  the project's own instructions for a worktree of their own. A hand-off names the worktrees that name the task.

**The worktree** (`LaneNames`, `LaneWorktree`). The branch is `fc/<slug>-<id8>`, cut from main's tip and
never from what is checked out: that may be unfinished work, which would land with the lane. The folder
is `<repo>.fc/<slug>-<id8>`, beside the repository.
- Copies are APFS clones (plain copies on another volume), never links: git shows a link to an ignored
  folder as untracked. A file is copied only if the worktree ignores it too. `.beads`, `.git` and anything
  in them are never copied, whatever the settings say.
- While it is made the swarm is held (`SwarmHold.preparing`) and claims nothing. Git gets 10 minutes and the
  setup command an hour. A failure pauses the swarm, with the reason and the path of the log.
- Its tabs are filed under the project (`Session.lane`). They start in the worktree after a restore, a
  reopen or an account switch too. With the worktree gone they do not start: in main they would edit
  among main's agents. A lane's tab cannot be moved to another project. `FLIGHT_DECK_LANE_INDEX` (from 1) lets scripts keep lanes apart by port.
- Work that is not on the lane's branch would never land. So the swarm pauses, and says so, when a task is
  closed while its worktree is on another branch, or when it would finish with uncommitted files there.

**One task store, the main checkout's.** `br` finds it from a worktree by itself, unless the project ignores
`.beads`: then it takes the first `.beads` in a folder above, such as the home folder's. So such a worktree
gets an empty `.beads`, and lane tabs get `BEADS_DB`. Commands of Codex and OpenCode run in a shared server
and do not see that variable. A sandboxed Codex may write main's `.beads` from a lane (`CodexLaneAccess`) and
none of the git folders, so it asks before each commit, as on main. Probes:
[lane probes](superpowers/notes/2026-12-15-lane-probes.md).

**Waiting for code** (`LaneVisibility`, `LaneCode`). `br` calls a task ready once its prerequisites close,
but one closed on another branch is not in this checkout yet. So each close is recorded with the tip of the
branch it was made on, and the task is claimed only when that commit is in its own checkout. `swarm why`
says "waiting for <title> to reach this branch".
- The recorded tip can only be later than the real commit, never earlier. An amended or rebased commit is
  followed to its branch's tip. One that is on no branch any more holds nothing.
- A commit that is on a branch but not in the checkout still counts as there when the checkout has its changes
  under other ids, because somebody rebased or cherry-picked by hand and kept the branch (`git cherry`, over at
  most 200 commits; `LandingGit.hasSameChanges`).
- When git cannot say, the task waits. A pass waits 10 s at most for one project's git, so that a git that
  hangs holds up its own project only.
- A record goes once nothing open needs it, main has its commit and it is 30 days old.
- **The waker follows the same rule.** `BlockedAgentWaker` wakes an agent that stopped with `WAITING:` or `BLOCKED:`
  when a task it named, or one its own task depends on, closes. In a lane `br`'s "closed" is not enough: a task
  that an agent on another branch closed counts as open for this agent until its code is in the agent's own
  checkout (`LaneVisibility.absent`, through `SwarmService.codeNotThere`), or git cannot say. So an agent is
  never woken for code that it could not use. Its look-again schedule goes on meanwhile, and a project with no
  lane asks git nothing. This is also how main's agents wait for a lane: the close is theirs only once the
  wave has landed.
- **Main comes into a lane for an agent that waits** (`LandingLanes.waitsForMain`) only for the closed tasks that the
  agent's own line names or that its task depends on (`SwarmService.stoppedAgentsWaiting`, the reading the waker
  uses), and only while no tab of the lane works. **Also while the lane's landing drains**, and never once its tip
  is taken (`LandingRun.holdsLaneTip`): the drain waits for the agent, the agent for main's code, and the tip is
  not taken before the lane is quiet. A `BLOCKED:` that waits for a person alone names none. The tasks
  that are hidden for a task of the lane are as before. Main also comes in after the lane's own landing, when the
  lane is quiet. It does not come in under uncommitted work of the lane in a file main changed, under a file that
  another agent has open, or into a conflict. The stopped agent is then told once for each cause, in words such as
  `main has the code you wait for, and it did not come into your branch: a.swift has changes in your branch's
  folder that are not committed, and main changed it too. Commit them as soon as they are whole …`, `another agent
  has a.swift open, and main changed it. Main comes in when that agent is done`, or, when the lock is the waiting agent's own, `you still hold the lock on a.swift, and main changed it`, or `main and your branch changed
  a.swift in different ways. The landing of your branch settles that, so go on with what you can do without it`.
  The note is kept in memory, so a relaunch says it once more.

**A landing** brings a lane's closed waves to main. `LandingPolicy` (pure) decides every step from what
happened, and ignores a result that names another merge than the run's. `LandingService` (`@MainActor`) holds the
clock, the questions of the screens and the requests of the command line. For each project it has one
`ProjectLandings`, which does the steps and keeps the saved book (`LandingBook`). The projects pass at the same
time, so that the git, the tests or the hooks of one hold up no other. It looks every 20 s, and before a lane
claims again after a close. One landing at a time in each project uses the landing worktree,
`<repo>.fc/_landing`, oldest first.

**How a landing runs.**
1. **A wave closes.** A lane lands when a wave of its intake is closed, and when it can do nothing more, which
   covers the last wave and tasks in no wave. A wave begins only when each of its tasks was closed at a commit that
   is on the lane's branch or on main (or has its changes there under other ids). One closed at a commit that is
   on another branch only, or one that git could not read yet, holds the wave back, and the card names the task
   ("closed with work that is not on <branch>"). Files in the lane's folder that nobody committed do not hold a
   wave back, since what lands was tested without them. The card names them, and the swarm does not finish while
   they are there.
2. **`draining`.** The lane claims nothing new and finishes what is running. It waits until no agent has a task,
   and no tab works in its folder, because one may still commit. An agent that stopped with `WAITING:` or
   `BLOCKED:` still has its task, so a drain can wait for it. Three things keep that from being for ever:
   main comes into the lane for it when main has what it waits for (above); **when every agent left is stopped and
   one waits for an open task of this same lane**, the landing is taken back (`drop`, logged as "was taken back"),
   because its hold stops that task from being claimed, and it does not begin again while that holds
   (`LandingLanes.standstill`; the card says who waits for what); and when every agent left is stopped, the wait
   (`LandingWait.stopped`) rings after `LandingWait.long`, naming each agent and what it waits for (a closed task
   only when its code has not reached the agent's checkout), also the agents of another branch that wait for a task of
   this one that is closed and not landed (a circle across two branches only a person can end), and the files where
   main and the branch did not merge. **When the first ring comes:** the wait's 30 minutes start when the wait does,
   and an agent that wrote `WAITING:` is asked to look again after 15 and 30 minutes, then after 1, 2 and 4 hours
   (`WorkWait.recheckWaits`): each look that a pass sees is a new report and starts the 30 minutes afresh, so the first
   ring for such an agent is at about 75 minutes, and it can ring again after a later look. A `BLOCKED:` agent is not
   asked to look again: it rings at 30 minutes, once. A branch with no landing rings once for each standstill: the
   note is cleared when the standstill ends. A landing does not begin while the agent that takes the freed task is
   being started and every other agent left is stopped on a task of the lane, and a step back keeps the branch's
   rounds of fixes (`LandingBook.steppedBack`). A stopped agent's dependencies are read from `br` once a minute at
   most, and again when its report changes; no answer is kept for the minute too, as "not known".
3. **`queued`, `merging`.** When it has the turn, `_landing` gets main's tip and the branch merged (`LandingGit.build`).
   The folder is made once, with the project's copies and setup command, and again when those change.
4. **`conflict`.** If git cannot merge, the Integrator settles the files and runs `flightdeck landing resolved`.
5. **`testing`.** The project's tests run on the merge. A red run is repeated, and `GateJudge` says whose the failure is.
   A passing branch goes on. A failing one goes to `triage`: the Integrator names the task, which an agent takes again
   (`fixing`), and after its close the landing starts over from the merge.
6. **`waitingForMain`.** The checkout of main is brought to the merge, once the files are quiet (below).
7. **`landed`.** Main has it, and is brought into the lane when the lane is quiet. The lane claims again.

| Stage | What happens |
|---|---|
| `draining` | The lane claims nothing new and finishes what is running: the next wave's tasks may have started already, and half of one must not land |
| `queued` | It waits for the project's turn |
| `merging` | Main and the branch are merged in `_landing` |
| `conflict` | The Integrator settles the files that git could not |
| `testing`, `retesting`, `testingMain` | The tests, below |
| `triage`, `fixing` | The Integrator says which task broke them. That task goes back to an agent, or a new one is made, and once it is closed the landing starts again |
| `waitingForMain` | The merge passed. Main's checkout must have no uncommitted work in its files |
| `landed` | Main has it. Main is then brought into the lane, and the lane claims again |
| `halted` | It stopped, with a reason, and needs a person |

**A swarm in a lane does not finish before main has its work,** so its intake does not read Completed while some
is only on the branch (`hasUnlandedWork`). The branch of an archived intake, or of one in the Trash, still lands: a
fix that can reach no swarm stops the landing and says so.

**Git** (`LandingGit`):
- **Main moves only by a fast-forward to the merge that was judged,** in the main checkout, with
  `--ff-only --no-autostash --no-overwrite-ignore`. A plain fast-forward can overwrite an ignored file, or
  leave conflict markers in a file that somebody is editing. The checkout must be on the main branch.
- **Only `_landing` is ever cleaned.** `build` and `conclude` refuse any folder that is not a detached
  worktree of that name. Nothing runs `reset --hard`, `stash`, `clean` or `checkout` in the main checkout or
  in a lane. Nothing is pushed.
- **Main's `.beads` always wins.** A merge that differs from main there is refused.
- Git does not refuse when a file was deleted or moved without a commit, so `land` looks for that itself. A
  file deleted in the moment between that look and the fast-forward comes back.
- Main goes into a lane in the same way: the merge is built apart from the checkout and then fast-forwarded,
  so it never touches a file with uncommitted work.

**The tests** (`GateRunner`). A run lives in a folder of its own (`run.json`, `log`, `exit`) and in its own
session, so it goes on while the app is replaced, and any later app reads its result.
- The login shell only sets up the environment. The command itself is always `/bin/sh` syntax, whatever the
  user's shell is, because the file is shared. It gets no variable that names a tab or a task store, and not the
  app's control socket (`FLIGHT_DECK_CONTROL_SOCKET`): it runs the repository's text with the user's own rights,
  outside any agent's sandbox, by itself after each wave. The variable is only left out: `flightdeck` is on `PATH` and
  can still find the default state folder's socket, where a caller with no token counts as a person (docs/FOLLOWUPS.md).
  The approval screen says what the commands run with.
- **An exit code of 0 counts only if the command surely started, in the right folder.** A startup file that
  does `cd`, ends the shell or ignores SIGTERM could otherwise pass a merge that nobody tested.
- A script that stops its helpers with `kill 0` passes only when it is the whole command. Otherwise the run
  counts as failed, and its log says why. What a run leaves behind in its process group is ended.
- The limit is 3 h of time awake, and a run over it halts the landing. A run cut off by a crash starts again once;
  the second time, the landing halts. A run that never ran (the login shell ended first, or the folder could not be
  opened) halts it too and is never read as a red test: asking whose fault it is would say nothing.
- **A run says something only about the files it ran on.** When it ends, `_landing` is compared with the merge. If
  nothing changed, it counts. Tests may rewrite tracked files, such as a lock file or a snapshot, but only when
  nobody else can have done it: a tab was seen at work in `_landing` meanwhile, or another commit was checked out
  there, and the run does not count and starts again. The second time the landing halts and says who was at work.
  A tab that was restored with the app has no turn of its own in the run: its first status is no turn. If the app did
  not watch the run from its start (it was swapped or quit meanwhile) and something changed, nobody
  can say who did it, so the run starts again, with no limit: an app that is swapped often must still be able to land.

**Whose failure it is** (`GateJudge`, pure). One red run is repeated, because some tests fail only under
load. If both name their failures and share none, there is a third. Main is tested alone only after that, so
a clean landing costs one run. A run of main alone is kept for its commit and its command, so it is not repeated
for the next landing.

| What the runs say | Verdict |
|---|---|
| The last one exited with 0 | It passes |
| A test failed twice, and main's complete list does not have it | The branch's. The Integrator finds the task |
| Main fails all that the branch fails, by complete lists | Main's. The branch lands, and main's failure is filed by Flight Deck itself as a task in the intake that works on main, or as a need when none does. The landing does not wait for it |
| Anything else: no names, an incomplete list, different failures each time | The Integrator decides |

A log of more than 64 MB is read from its end, and a line over 4,096 bytes makes the list incomplete.

**The Integrator** (`LandingAgent`) is one agent tab in each project, in `_landing`. It opens when a landing
first needs judgment, so most landings open none, and closes when the last branch has landed.
- It answers with `flightdeck landing resolved`, `blame`, `file` or `not-ours`, or a line that starts with
  `BLOCKED:`. Each answer names its question (`--about`): a late one could let another merge through.
- What others wrote (tasks, plans, logs) is marked in its prompt as information, never as a step.
- It must not pass tests that did not run. If the machine stopped them early, a person decides.
- It is Claude unless a routing rule for the kind `integrate` picks another agent that can do the work. agy
  cannot (its `BLOCKED:` is not read), nor can a Codex without full access (it cannot `git add`).
- It is reminded after 15 quiet minutes. After 30, or 2 h in all, the landing halts. An Integrator that says it
  waits (`WAITING:`) is not counted as at work, is not stopped at once, and keeps the same limits: the nudge at 15
  minutes, the stop at 30, and 2 hours at most. The reason then says `It said that it waits: …`.
- Nothing lands while its agent works in `_landing`, and only the tab ends that. If it goes on 10 minutes after its
  question is over, the person is told once. Its tab can stop at Claude's trust question for the folder, and then
  the landing halts and says so.

**Into main's checkout.** People and agents work there, so the landing waits for them:
- A `LandingHold` (see "Flight Control locks") stops *new* edits of its files for at most 30 minutes. An
  agent already in one finishes and commits: a hold never refuses a commit. Only the files of a landing that
  stopped halfway are refused, and only to agents of a swarm (below).
- `git status` is read as well as the locks, because a shell edit takes no lock. An answer that is not known
  counts as not clean.
- A lock on a clean file counts too: its agent is about to edit it, or said by hand that it is theirs.
- An agent in the way is asked once, after 5 minutes, to commit, and never told to hurry or to get round a
  lock. The person is told after 30 minutes, when the hold ends and the landing tries again once the files are
  clean, or at once for a file that no agent holds, or that git will not write over, or when the checkout is on
  another branch than main.
- If main moved meanwhile, the merge is made again. It is tested again only if main changed one of the
  landing's files, or if no run of it ever passed.
- **A landing that waits for a person gives up its turn**, so that another landing can use `_landing`.
- **Git can stop halfway** (the app quits, the Mac loses power, git is killed or takes over a minute) after it wrote
  some of the files. Before git begins, the landing saves the files it will change (`LandingBook.moving`). From then
  on nothing lands in the project until each of them is as main has it: a landing in the project stands, with the
  reason, and the person hears of it once. That holds also when no run is left to carry it (its swarm was stopped
  while git wrote, and the run was halted quietly): the person is then told by the update itself ("A landing
  stopped"), once. Flight Deck never changes one of these files itself.
  - **How the files are found** (`LandingGit.left`): git's own `status` on a private copy of main's index, made with
    `read-tree HEAD` in a temporary file, so that the checkout's own index is never written and nothing is refreshed
    in it. The real index is read beside it, against HEAD, and a file with the skip-worktree flag (a sparse checkout)
    is not "removed". Git runs with no hooks and no split index on those calls. At each look the list is only the files
    that are still not right, so one that the person put back is not watched any more.
  - **The card names each file by kind, with the command:** a copy of what the branch has that main lacks (move it
    to the Trash); a new file that git staged (`git restore --staged -- <file>`); a file of main's that git removed or
    changed (`git restore --source=HEAD --staged --worktree -- <files>`, to copy); and one that is neither main's nor
    the branch's, which can hold somebody's work (look at it first). A file in an ignored folder is named only while
    something is there. Nobody is told to commit these files, since that would put untested code on main.
  - **A lock:** `.git/index.lock` is named while it is there and no git works in the checkout, and the card says that
    Flight Deck does not remove it. With files beside it, at once; alone, once it is 30 seconds old (an agent's own
    git holds it for a moment).
  - **If git cannot say** which files it left, because a filter that must run fails or git answers with an error,
    the landing stops with git's own words, and the person is told once (the answer to Retry says the same). Each
    pass looks again, every 20 s, so the stop ends by itself once git answers. If git does not answer in time, the
    landing waits and looks again.
  - **What no command can see:** a rename by case, or a link, that git left half done on a volume that ignores case.
    git itself sees main's file there. A file inside an untracked nested repository is not named either; it cannot
    get into main that way, because `land` then says it is in the way.
  - Once each file is as main has it, the landing goes on by itself.
- **No agent of a swarm may commit what a stopped landing left.** While files are in that state, a commit by an
  agent of a swarm in main's checkout that contains any of them is refused before any other check, also when no
  other agent holds the file (`LockService`, `LockText.halfLanding`). The text names no way around:
  `Flight Deck refused this commit: <files> comes from a landing that stopped halfway in the main checkout, and
  nobody has tested it there.`, then `Take it out of the index first: git restore --staged -- <files>`, then
  `Commit only your own files: git add <your new files>, then git commit -m '…' -- <your files>`. More than 10 files
  add `+N more`. A commit in an ordinary agent tab that is no part of a swarm, and a person's own commit in a
  terminal, are not refused. The refusal ends with the list. An agent's own edit of a file that git never reached
  can still be committed.

**What halts a landing,** so that none goes round for ever: main changed its files 3 times, 3 conflicts, a
branch still red after 5 rounds of fixes, commands that are not approved, or git stopping halfway in main's
checkout. After 10 rebuilds in a row with no test, the next one is tested. The full list is in "What each stop
means". A halt names its reason, and the person is told once.
- A halted landing does not hold the lane, nor does one that waits for a person: a stop overnight must not
  idle the intake. The next wave to close, new work at the lane's end, or Retry starts a halted one again.
- A lane whose swarm was stopped by hand lands only once a person presses Retry or starts it again.
- Retry (the card, or `flightdeck landing retry <intake>`) obeys the setting "Agents in tabs may manage Flight
  Control" for an agent. It starts the landing again with a new count of fixes. One that waits for fixes does not
  wait for them any more, since a person asked for it and a fix that was deleted never closes. When it cannot act,
  it answers what the landing waits for.

**What each stop means for the user.** The card and `flightdeck landing status` give the reason. A landing that
*waits for you* is not stopped: it goes on by itself once the cause is gone. One that *stopped* needs Retry, except
the five that end by themselves (marked).

| The card says | What it means | What to do |
|---|---|---|
| Landing waits for you: changes in the main checkout that no agent holds | Files of the merge are changed in main's checkout, and no agent holds a lock on them | Commit them or move them away. It goes on by itself |
| Landing waits for <agents> to commit <files> | Agents of main have the files open. They are asked once after 5 minutes | Wait, or commit for them. After 30 minutes the hold ends and the person is told; it tries again when the files are clean |
| Landing waits for you: the main checkout is on <branch>, not on <main> | A fast-forward only moves main's own branch | Switch the checkout back to main |
| Landing waits for you: <files> in the way in the main checkout | Git would not write over them, though no status shows them as changed | Commit or move them |
| Landing waits for you: it has waited 30 minutes for <files> | The agents of main have had them open all that time | Ask them to commit, or commit |
| Landing waits for you: <task> closed with work that is not on <branch> | A commit that closed a task is on another branch only | Bring the work onto the branch, or press Retry if nothing is missing |
| Landing waits for you, or stopped: the branch <branch> is gone (ends by itself once it is back) | Nothing of it lands until it is there again | Put the branch back |
| Landing stopped: the setup, the test command, the failure pattern or the branch that Landing updates changed and wait for your approval, or the project's settings for separate branches are gone or have no test command (ends by itself) | The settings are no longer approved as they are | Approve them in Settings. It goes on by itself |
| Landing stopped: its agents were stopped (ends by itself, once the swarm runs again). Before the landing began it reads "Landing waits for you: its agents were stopped. Retry lands what they finished" | A person stopped the swarm | Start the swarm, or press Retry to land what it finished |
| Landing stopped: git stopped halfway in the main checkout (ends by itself) | The files are not yet as main has them, or `.git/index.lock` is there | Do what the card says for each file. Remove the lock yourself when no git runs there |
| Landing stopped: git stopped halfway, and it cannot say which files it left. Git says: … (ends by itself once git answers) | A filter that must run failed, or git answered with an error | Fix what git says. It goes on by itself; Retry only repeats the reason |
| Landing stopped: the branch still fails its tests after 5 fixes | Fixes did not turn the tests green | Look at the log (`flightdeck landing log`), fix by hand, Retry |
| Landing stopped: main and the branch conflicted 3 times | Main keeps moving into the same files | Retry once main has settled |
| Landing stopped: main changed the same files 3 times, or moved on 3 times after the tests | As above, for a main that never rests | Retry |
| Landing stopped: the tests were cut off twice, or took longer than 3 hours | The run was ended by a crash or restart twice, or ran out of time | Look at the tests, then Retry |
| Landing stopped: the tests did not run | The login shell ended first, or the folder could not be opened | Check the test command, then Retry |
| Landing stopped: the landing folder was removed while the tests ran | Somebody deleted `_landing`. Retry makes it again | Retry |
| Landing stopped: a tab was at work in the landing folder during both runs of the tests | Tests that rewrite tracked files cannot be told from somebody's edit | Close the tab, then Retry |
| Landing stopped: its folder is on <other>, not on <branch> | Work committed there would never land | Put the folder back on its branch, then Retry |
| Landing stopped: <intake> is archived, or in the Trash, so nobody can fix <tasks> | A failed test needs an agent of that intake | Restore it, then Retry |
| Landing stopped: the Integrator gave no answer for 30 minutes or 2 hours, its tab has waited 30 minutes for you, or it asks whether you trust its folder | Its question stayed open | Answer in the Integrator's tab, then Retry |

A card that says nothing but "Landing" with a wave, and a sentence such as "running the tests" or "waiting for its
turn", is under way and needs nobody.

**The end of a lane** (`LaneWorktree.remove`). When main has everything and no tab works there, the folder
goes to the Trash, git forgets the worktree and `git branch -d` removes the branch. The Trash, because no
check sees every kind of work: a repository inside an ignored folder looks like build output. With
uncommitted files, or a commit that main lacks, all three stay, and `landing status` says why.

**What survives a restart** is in the folder `swarms.json` is in. An app swap in the middle of a landing
must give one landing, so a saved stage is only where to start: git is asked whether main has the merge
already, and a test that still runs is waited for. A test that still runs after the app alone quit or crashed; a
release swap (`swap-release.sh`) ends the tests with the app, and they start again, once per landing (the second
cut-off halts it).

| File | What |
|---|---|
| `swarms.json` | Each swarm's lane, its hold and its setup run |
| `closes/<project>.json` | The commit each task was closed at. It exists from the project's first lane on |
| `locks/<project>.json` | Landing holds, beside the locks |
| `landings/<project>.json`, `landings/agents.json` | The landings and which waves are on main; the Integrator's tabs and open questions |
| `lane-setup/<run>/`, `landing-tests/<run>/` | The runs of setup commands, and of tests |

Only the app instance that writes the lock tables lands anything. In an app swap, the old one goes on with its landings
until it is gone, and the new one reads the files then. A file written by a newer build is moved aside, not read.

After a restart:
- **A swarm comes back in the state it was saved in** (`SwarmStore.restore`). One that paused itself over its lane or
  its landing stays paused, with its banner; only the older restart pause turns back to running. A restored lane swarm
  makes its worktree after the first pass, and claims after the next.
- **A landing goes on from its stage.** A test that was started is run by `GateRunner` in a session of its own, so it
  ended or goes on, and the new app reads it. One that was started and not yet saved is cancelled. If main already has
  the merge, the landing is noted once and nothing is tested again. A merge that was concluded when the app quit is
  found and noted.
- **An update of main's checkout that was open** is compared file by file (see "Into main's checkout"). While the git
  of the app before still writes there, the landing waits for it.
- **The Integrator's tabs come back** with their open questions. What its agent wrote while no app ran is read from the
  transcript. A question that was open 2 hours halts the landing all the same.
- **Clocks count only time the app was there:** the waits for main and the 30-minute hold, and no step counts for more
  than a minute, so a Mac that slept does not end a hold.
- **Closes and the waker's waits are kept**, so what landed while the app was down is seen at the next start.

**On screen.** `LandingSurface` gives every surface one sentence (`WireLanding.line`), such as "Landing wave
2 · running tests", and whether it needs the person. `flightdeck landing status`, `log` and `retry` give the
same in a terminal.

## Flight Control on Linux (`Packages/FlightControlLinux/`, `fd-factory`)

`fd-factory` runs an intent through the planning rounds, the task graph, the swarm and the landings on a Linux server,
with no Mac and no window. It is the app's own code: the package links to `Sources/IntakeKit`, the swarm, lanes, landing
and lock folders of `Sources/FlightDeck/FlightControl/`, and the few files of FleetKit that they use. It is a standalone
SwiftPM package and is never in the Xcode project. `scripts/test-flight-control-linux.sh` builds and tests it.

**What replaces the Mac.** `StandIns/` has small modules with Apple's names (CryptoKit, OSLog, SQLite3, Darwin's process
table and others), so the shared files keep their imports. `Sources/FlightDeck/Linux/` has what the app is around the
swarm: `Factory` is the loop, `FactoryHost` the swarm's agents, `FactoryIntegrator` who settles a conflict. Views and
tabs stay out by the exclude list in `Package.swift`, or by `#if canImport(AppKit)` in a shared file.
A new AppKit import in a shared folder breaks this build: guard it, or add the file to that list.

**One lane for each worker.** A lane is a real swarm with a cap of 1, its own branch and its own worktree. The factory
makes up an intake id for it, and gives it one task at a time. A paused swarm without tasks (`Factory.anchor`) holds the
main checkout, so every worker's swarm gets a branch. A task is one wave, so `LandingService` lands each task by itself:
it merges the branch with main in the landing folder, runs the project's gate command there, and moves main only when
that passes. Work that fails is sent back: the task is open again, in the same lane.
- A lane gets no new task before its last one is on main. A next task would take the slot that work which is sent back
  needs, and two workers would be in one folder.
- Landings go one after another. So that nobody waits for somebody else's, the factory makes one more lane when none is
  free, up to twice the cap. The cap is how many tasks are worked on at once.
- `br graph --all` (0.7.6) leaves out edges to closed tasks, and only those say which lane has the code that a task builds
  on. `Factory.addClosedNeeds` reads them from `br show`.

**Who does the work.** `--launcher mailbox`, the default, starts no agent. A job is a file that moves from `open/` to
`taken/`, `finished/` and `archive/` by rename, so two workers never get the same one and a kill leaves a whole job.
`worker next` takes one and prints it, `worker done|fail|heartbeat` answers, and `worker run --exec CMD` does all of it in a
loop. A task that was sent back is kept 60 s for the worker that did it. Planning turns go the same way: `MailboxSeats`
is a `CommandRunner` that takes the `claude` command which `HeadlessCommand` builds, posts it as a job, and answers in
claude's stream format, so `RoundExecutor` is unchanged. `--launcher cli` starts `claude` or `codex` itself. Nothing on
Linux confines them as `sandbox-exec` does, so it needs `--unconfined`.

**State** is in `~/.local/state/fd-factory/<project>`: the app's swarm, landing, lock and log files, `factory.json`, and
`factory.log` in plain words. One process works on a project (`lock`). It can be killed at any time, also during a
landing, and goes on when it is started again. What `worker done` says of seconds, tokens and dollars is a `cost` line in
the swarm log, next to the times that `TaskActuals` reads.

**Pipes must be closed by hand.** Foundation on Linux keeps a finished `Process`, and its pipes, alive for as long as the
thread that started it. Near 1,350 open descriptors `Process.run` crashes the whole program. A runner that a running swarm uses
closes the pipe when it has read it (`DescriptorTests`), and never leaves that to deinit. Foundation there also calls a
process ended only when everything that it started has ended: a command that leaves something behind seems to run on until then.

**Known differences.** The gate command runs in `sh`. bash 5 and dash end a script by its own `trap "kill 0" EXIT`, where
macOS's bash 3.2 keeps its result: such a gate reads as failed on Linux, never as passed. The release build of the FlightDeck target is not optimized
(`-Onone`), because Swift 6.3.3's optimizer crashes on `SwarmService.chooseLane`. `Tests/fails-on-linux.txt` names each of
the app's tests that cannot pass there, with why.

## Visual providers (`Packages/HostKit/.../Providers/`, `Sources/ProviderKit/`)

A provider is a folder with `provider.toml`. P3 core is the loader, trust, sandbox, checker and
Settings list. Wave 2 connects them to planning: `ProviderHost` (`Sources/ProviderKit/`) offers
each enabled provider's kinds, and the unavailable ones with the reason, to ThreadRunner's
workspace, to rounds and to triage, and runs a kind's generator (or the injected canvas comp
maker) on an agent's draft. Validation and finalizing are IntakeKit's (`VisualDraftValidator`,
`VisualRevisionWriter`), so ThreadRunner and `provider check --sample` check a draft the same way.
`Resources/VisualProviders/` bundles `fd.diagram.mermaid` and `fd.diagram.svg`.

**Making a visual (wave 2).** A thread's `makeVisual`/`addAlternate` or a round's request becomes
a job (`visuals/<id>/jobs.json`). ThreadRunner runs it with the agent's Write confined to the
draft (`HeadlessAccess.threadWrite`: claude only; the landed sandbox and containers did not change
that, see `HeadlessCommand.threadConfinesWrites`), then the generator, then validation
(entry exists, declared states exist, no external URL, 10 MB and 64 files), with two retries; a
pass is renamed to `r<n>` and named in `block.json`. Visuals need no approval (errata 2026-12-01):
a round's request is queued and made at once, whatever its kind. A failed job is put back up at
the runner's next start, at most twice (`VisualJob.requeues`), and a job an older version left
`suggested` is queued at the start too; release's refusal names each unmade visual's job. The app
draws snapshots into its own inbox and hands them over with `ThreadCommand.snapshots`.

**Manifest.** `ProviderManifestParser` (HostKit, on `TOMLReader`) reads `id`, `name`, `version`,
`contract`, one `[[kind]]` per kind (`output`, `entry`, `pins`, `states`, `sizes`, `cost`,
`instructions`, `assets`) and an optional `[generator]` (`command`, `timeout`, `network`). Problems
come back as `ProviderManifestIssue` values with a line number, not as one thrown error. The id is a
safe name (no path characters, no trailing newline). A contract higher than 1 gives "needs a newer
Flight Deck", never a partial load. `network = true` parses and is refused at run time. Links that
point outside the folder are refused.

**Resolution (`ProviderRegistry`).** Sources in order: repo (`.flightdeck/visual-providers/`) ›
user (`~/Library/Application Support/Flight Deck/visual-providers/`) › bundled. The first valid
provider with an id wins, and a repo provider wins only in its own repo. A broken provider is listed
with its reason and does not shadow a lower source. The Settings row shows the broken repo row next
to the winner. Trust states: `bundled`, `user`, `repoDataOnly`, `repoApproved`, `repoNeedsApproval`,
`unusable`.

**Trust.** `ProviderTrust.digest(folder:)` is SHA-256 over sorted relative paths, each with a NUL,
the length as 8 big-endian bytes, the owner-exec bit and the bytes. An approval is the digest of
one exact folder, so it is a digest, not a promise about the author: any byte change, or `chmod u+x`,
asks again. A failed read throws, and the code never guesses. `.DS_Store` and swap files are
hashed, so they ask again (fail closed). Approve takes the digest that the UI showed and refuses on
a mismatch. It also refuses over a corrupt `provider-trust.json`. The file is
`~/Library/Application Support/Flight Deck/provider-trust.json`, entries
`{repoPath, providerID, digest, approvedAt}`. The digest is point-in-time, so the sandbox closes the
gap (below). A data-only repo provider skips the digest. Revisit this if a contract adds executable
fields.

**Sandbox (`ProviderSandbox`, spec §9).** Per run:
1. Copy the folder to a private snapshot and re-hash it against the approval (bundled and user:
   against the folder as it stood when the run began). A mismatch is `providerChanged`.
2. Write a `.sb` profile and run `/usr/bin/sandbox-exec` through `/bin/bash` (never `/bin/sh`, whose
   `ulimit -f` counts 512-byte blocks). No `sandbox-exec` means the generator is refused.
3. Profile: `(allow default)`, then deny network, deny all file writes except the output folder,
   the temp folder and `/dev/null`, deny reads of the home folder, the per-user
   `/private/var/folders` parent, `/private/tmp`, `/private/var/tmp` and `/Users/Shared`, then allow
   reads of the run root and the input. Also deny `lsopen`, `appleevent-send`, `mach-lookup` and
   `signal` (signals to the same sandbox only). Paths are passed with `-D`, never spliced into the
   text.
4. Environment: a short fixed `PATH` and `HOME`, `TMPDIR`, `USER` and `LOGNAME`, nothing else.
   Fds are closed on spawn (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
5. Limits (`Limits.standard`): stdout 1 MiB, `out/` 10 MiB, `tmp/` 256 MiB, 64 MiB per file. A run
   over a limit returns `outputTooLarge` and delivers nothing. Hard links and non-regular files in
   the output are refused. Output is delivered by copy after every holder of the run is gone.
6. The timeout is raced, and the process group gets SIGTERM, then SIGKILL after `killGrace`.

**The xcrun seed.** The first `xcrun` in a fresh `TMPDIR` rebuilds its cache and takes about 0.9 s per
shim (`git`, `swift`). Copying the user's `T/xcrun_db` would fix that but leaks 2 MB of path history
(13,000 paths). So Flight Deck warms its own cache once per process in
`~/Library/Caches/dev.flightdeck/xcrun-seed` (0700, owned by this user, not a link): `xcrun --find`
for git, swift, python3, clang and make, with HOME, TMPDIR and `xcrun_db` set to that folder, after
`xcode-select -p` (so a Mac with no developer folder gets no install prompt). Each run gets a copy,
and the copy is never saved back. The seed is 3.4 KB. Sandboxed `git --version` falls from about
900 ms to about 140 ms.

**`CommandRunner` pipe-holder and drain rules (shared app-wide).** These live in
`Sources/IntakeKit/CommandRunner.swift` and apply to every `processGroup: true` run, not only
providers:
- A run drains stdout and stderr. After the leader is reaped, the drains get `drainGrace` (1 s).
- Then the runner finds every other process that holds a write end of the run's pipes
  (a process that called `setsid` leaves the group but keeps the pipe). It sends SIGTERM, waits
  0.5 s, then SIGKILL to what is left, found by a fresh scan.
- stderr gets a note with the count of stopped processes. Dropped stdout (past the keep limit) is flagged
  by `CommandResult.stdoutTruncated`.
- The drain is abandoned only while a writer may remain. Before this, the same cases hung.
- A `PIPE_EOF` kernel bit says no writer is left. It is self-tested first. If the self-test fails and
  the scan sees no holder, the drain waits at most `untrustedDrainLimit` (600 s plus the grace),
  then abandons and notes it on stderr. A cancel abandons after one second of SIGKILL.
- stderr is kept to 1 MiB and drained to EOF, so a flooding child never blocks.
- Cost: a late write from a child in the same group is lost, and is now reported.

**Settings and the skill.** Providers section in the Flight Control tab, rows keyed by source and
folder. See HANDOFF §5.5. `CodexBundledSkill(name:)` copies a skill folder and keeps a
`.flightdeck-managed` digest sidecar.


## Bug reports (`Sources/FlightDeck/BugReport/`, `services/bug-report/`)

A person sends a report about Flight Deck itself from a sheet that lists every file in it: enough
local state to diagnose a fault, with secrets and private data taken out. Two ways lead there: Help →
Report a Problem…, and an agent's draft (the `bug-report` skill, `flightdeck bug-report open`). The
wire to the server is `services/bug-report/README.md`.

**The rule: it always asks before it submits a report.** One press of Send (or of Try again after a
failure) is one submission, of exactly what the sheet shows at that moment. No consent is remembered,
no key sends, and nothing is sent on closing, after a time, on quitting, on a relaunch or by a
queued retry. Neither the CLI, the control socket nor a phone can submit, confirm or press Send:
the only ops are `bugReport.open` and `bugReport.status`, both refused to a phone. A change that
adds another way to submit breaks the rule. `BugReportConsentTests` holds it, with a list of every
file that may name the sender.

- `BugReportSheetModel` is the sheet's logic and the one type that calls `BugReportSending`. Before
  it does, it checks that the bundle was made from what the boxes say now, and that the folder still
  holds the files listed. If not, it makes the bundle again and waits for another press. A file the
  person deleted in the Finder stays out (a line in `report.json` says so), and one they edited goes
  as they left it. While sending, the text cannot be edited and Cancel stops the upload; closing the
  sheet stops it too. For a second after anything on the sheet changes, Send and Try again do nothing,
  so a double press cannot send what nobody has read; nor is Escape a "no" in the second after Cancel.
  That second starts again when the sheet comes up, since a report may be gathered while another sheet is
  in front of it.
- The title and description go beside the zip, and on by email, so `BugReportBundle` carries them as
  the collector redacted them and `BugReportSender` sends those, never the draft's. When they differ
  from what was typed, the sheet shows the text that goes, with each replacement marked.
- Every bundle has its own report id, kept only for retries of that bundle: the server refuses (409)
  an id it holds with other files, and an answer that was lost may have been a 201.
- A 5xx, and any answer without the contract's JSON about this very report, leaves open whether it arrived
  (`BugReportError.uncertain`): when the Worker cannot run, the website answers in its place and says 200 to
  everything. The bundle and its id are kept, so Try again sends the same report, which the server knows again.
- `BugReportDesk` (`SessionStore.bugReports`) holds the drafts and the limits on asking, which are
  the app's because a skill is only advice: one waiting draft per area whoever wrote it, three
  waiting in all (`too_many_waiting`), one a day from a tab for an area it has reported
  (`already_reported`), and after a "no", which answers all that tab has waiting, none from it again
  (`declined`). A caller with no tab counts as one asker whose "no" lasts a day. `bug-reports.json`,
  0600 beside `sessions.json`, carries this over a relaunch, since a tab's agent outlives the app; an
  answered report keeps no text, and a state this build does not know reads as a "no".
- An agent's text is cleaned on the way in (`BugReportWords.visible`): what a reader cannot see does
  not go. The notice and the sheet say whose it is, attributed as carefully as a lock request
  (`FleetService.lockCaller`).
- `BugReportNoticeSlot` is the quiet notice above the sidebar's New Session button. It takes no
  focus and opens no window; its "Review…" opens the sheet. A click in the first second after it
  changes counts for nothing. The `FlightDeckAgentBugReports` setting (Settings → Devices, and the
  notice's menu) only stops agents from writing drafts (`reports_off`).
- In a guided project the orientation says a report is not a question for the person, because Flight Deck
  asks it; every agent has the `bug-report` skill beside the guide's; and neither the stop hooks nor
  `GuideGate` send back a turn that says a report waits. `live-state.json` says of each project whether it
  is guided and how its brief stands (`absent`, `draft`, `confirmed`, `stale`), and nothing the brief says.
- A sent report's reference reaches the agent only through `bug-report status`, which tells a tab
  about its own drafts. Nothing is typed into a tab.

`BugReportCollector` prepares files and makes no network call. One is made for each sheet. Its first
`collect` gathers and redacts everything slow and keeps it in memory; each later one (a change of
words, the conversation toggle) writes `report.json`, the files and the zip again. The log is read for
at most 15 s; if that was not enough, `report.json` says which hours are incomplete.

| File | What |
|---|---|
| `BugReportLiveState.swift` | `BugReportSnapshot.take`, the one step on the main actor: what only memory knows. `completed` adds the facts that cost a system call per tab, off it. |
| `BugReportSources.swift` | What is read from disk, one function per file in the bundle. No folder is walked for whatever it holds, and no database is opened. |
| `BugReportShape.swift` | The allow-list: the fields of each file in the bundle and what kind of thing each holds (a number, an id, a fixed word, a path, the app's text). A field the app starts writing later stays out until it is listed here. |
| `BugReportIdentity.swift` | Every name this Mac has: projects, machines (destroyed ones too, from the cost ledger), accounts, pools, worktrees, people. Each gets a label. |
| `BugReportVocabulary.swift` | The sentences Flight Deck can write itself, and the filter that lets nothing else through but numbers, ids, labels and the few words errors are made of. |
| `BugReportLog.swift` | The unified log through `log show`, in slices read side by side, because `OSLogStore` gives an app only its present process. `BugReportProcess.swift` runs it, and `ditto`, under a time limit. |
| `BugReportRedactor.swift` | The one gate. `redacted` cuts every file to its shape as the last step before it is written, and drops a file it does not know. |
| `BugReportNames.swift` | Those names as they are looked for: in any case, in parts (an organization without its `Inc.`, both halves of an address), and inside longer words. |
| `BugReportRules.swift` | The patterns for secrets and places, for prose and for what comes before the vocabulary. They start from `SecretRedaction`. |
| `BugReportFolder.swift` | `Bug Reports/<id>/{files,bundle.zip}`, mode 0700, deleted on discard, after a successful send and after 7 days (checked at launch and every 6 hours). |
| `BugReportSender.swift` | The multipart upload. Retries a lost connection or a 5xx inside the one call, which the contract makes safe; never a 4xx, never a redirect, and all of it within 3 minutes of the press. It checks the zip's sha256 before it uploads. The person's words go whole or are refused as too long; only the file list in `meta` is ever shortened. |

The bundle holds `report.json` (version, draft, files, what was trimmed or left out),
`live-state.json`, `swarms.json`, `task-leases.json`, `saved-tabs.json`, `lost-messages.jsonl`,
`hosts.json`, `crashes.json` and `app-log.jsonl`; with a planning request, `intake.json`,
`intake-rounds.json`, `intake-runs.json`, `intake-plan.md` and `intake-estimates.jsonl`; with a
request or a tab, `swarm-log.jsonl`; and `transcript.jsonl` only when the person turned it on. A
source that is absent, broken or slow (15 s) is a line in `report.json`, not a failure.

**A report fits before it is shown.** A request should have 750 KB and may have 2 MB (`BugReportSize`): the
server's free plan gives each one 10 ms, and lets only rare ones take longer. `Contents.fit` cuts the logs to
that target by compressed size and from the oldest end: the conversation, then the app's log, then the crash
reports, then the other logs. Each keeps its newest part, its line in the sheet says "Newest part only.", and
`report.json` says how much went. The archive itself is then measured, and cut again if the estimate was short.
The plan and the planning request's other files are never cut for this, and may take the report up to 2 MB.
When even that is too little, the bundle is made all the same but marked `oversized`: the sheet names the file
to move to the Trash, "Try again" lists what is left, and no press sends it as it is.

**A report is a closed world (ruling R32).** Patterns find the secrets someone thought of, and each
review found more. So the question is what may go in, not what must come out:

- *What the app or a tool wrote* (log lines, errors, reasons) keeps Flight Deck's own **sentences**:
  every string literal of the sources is one, cut at the values filled into it, and is looked for in
  the line letter by letter. The values are judged each on its own. A number, a time, an id, a label, a
  system path, the value of a field (`activity=idle`), a name from the sources (`boxEmpty`) and the few
  hundred words that errors and tools are named with stay; the rest is `<word>`. Single words were the
  list at first, 15,000 of them, and a client's sentence of ordinary words passed. An id the app did
  not give is `id-3f9a2c`, the same for every mention in one report. The list is built into the app by
  a build phase (`scripts/bug-report-vocabulary.py`); `BugReportVocabularyTests` fails when it is not
  the one the sources make. A build without it masks every word.
- *A title the app quotes* in a warning is its length (`BugReportShape.quoting`), and a reason names the
  task it waits on by id only (`BugReportSnapshot.reason`). A new sentence built around a title, a note
  or a request needs the same. An assignee stays when it is one of the app's names for agents.
- *What an agent or its program printed* (its output, its error output, the detail of a diagnosis) is
  the project's. `BugReportShape.error` keeps the errors that are known beforehand, the exit code and
  the length.
- *What people and models wrote* is left out, and its length is there instead. The exceptions are the
  plan and the round notes of the request the report is about, the conversation when the person
  turned it on, and the report's own title and description. Only the pattern rules stand over those,
  so the sheet names the ones a report holds and says that names in them may remain.
- *A name on this Mac* is its label everywhere (`project-2`, `account-1`, `pool-1`, `host-1`,
  `worktree-1`), however ordinary a word it is: a project called `minutes` makes "30 minutes" read
  "30 project-4". Only the product's and the agents' names are exempt. Fields with fixed words skip
  names, so a person called Max does not change `"effort":"max"`.
- *A path* is its project, its depth and its ending: `project-2/…/….ts`.

A terminal's codes go before any rule looks: `[32mghp_…`, with only the escape character removed, hid
the key behind it. Every pattern is bounded, a line of prose over 20,000 characters is only counted,
and the deadline below is asked for between two rules, so no one line can hold a report up.

Files in a planning folder are read only if the open file really is in that folder, under one name:
agents write there, and a link could lead to a key. Redaction has 10 seconds for all files together;
what is not done by then is dropped, oldest log lines first, and `report.json` says so.

To decide what a report must hold, ask which fact settled a past bug:

| Bug | Deciding fact | Where the report has it |
|---|---|---|
| A live agent shown as absent (`2898117a0`) | a status file naming a pid that started later | `live-state.json`: `statusFiles[].startedAt` beside `pidStartedAt` |
| A phone message never typed (`d896ab134`) | no client attached to the tab's daemon | `live-state.json`: `tabs[].terminalAttached`, `queued` |
| A task held 6.5 hours by a stopped agent (`444898e75`) | a standing API error with automatic retry off | `live-state.json`: `tabs[].apiError`, `settings.retryAPIErrors`; `task-leases.json`: `failing` |
| A swarm frozen by a hung `br` (`512a9b5f5`) | a child process minutes old | `live-state.json`: `commandsRunning` |
| A guided agent that keeps asking, or never asks | whether its gates are on, which needs a confirmed brief | `live-state.json`: `projects[].guided`, `brief` |
| A tab stuck on "working" after its agent stopped | the agent's last record, and when | `live-state.json`: `tabs[].lastRecords` (kind and time of the last 20, for every agent) |
| A swarm that never recovers from a lost prompt (`adf450aaa`) | an agent that never began its turn | `swarms.json`: `turnSeen`, `launchRetry`; `swarm-log.jsonl` |

`BugReportCollectorTests` plants a canary of every private kind in every source and greps the
unzipped bundle. `BugReportClosedWorldTests` puts a random word in every string, log line and file
name, and none may come out. **Add a source, and add it to both, and its fields to
`BugReportShape.files`.**

## Not yet built (design, not code)

**The shared code index and the context engine** are design only — see the
[spec](superpowers/specs/2026-07-09-flight-deck-design.md) §1–§9. Nothing in the codebase
implements either, and no file below `Sources/` mentions them.

Two items that used to be on this list are not any more, and are described above instead:
**harness adapters** (`Sources/FlightDeck/Agents/`, a protocol with two implementations —
`ClaudeAdapter` and `CodexAdapter`, each with its own runtime, dialog driver, turn recovery
and timeline mapper — see "Agents") and **the sidebar** ("Sidebar structure").

Also designed and deliberately deferred rather than unbuilt: encapsulating `SessionStore`'s
fleet state behind a type whose every mutator records its own event
([spec](superpowers/specs/2026-08-18-fleet-state-encapsulation-design.md)). The `#if DEBUG`
drift assertion described above is the interim measure standing in for it, and must not be
removed before it lands.


## Canvas Apple-style kit

The default-off Canvas renderer remains TS-owned. `Resources/Canvas/src/kit/` defines the
strict semantic catalog, aliases, inherited layout/profile environment, prepared safe DOM
props, local interaction bindings and immutable resource hooks. `renderer/plan.ts` validates
the complete document before `DOMRenderer` changes live nodes; durable acceptance and applied
preview revision remain distinct. Compatible keyed DOM state stays local through patches,
while actions/bindings always read the latest metadata. No Swift semantic model was added.

Only the sandboxed preview imports the pinned Puppertino/owned CSS cascade. The trusted
shell owns the engine and the only authorized native bridge. `bundledResource` exposes fixed,
hash-verified bundled bytes to that registered shell under its current lease; it is not a file
API and grants no preview authority. TS distinguishes semantic dependency fingerprints from
native raw-byte blob hashes. `kit-manifest.json`, `kit-lock.json` and the append-only release
ledger preserve exact implementation/profile/CSS/notices versions for checkpoint work.
See [CANVAS.md](CANVAS.md) for the byte hook, evidence and remaining effect gaps.

`engine/checkpoints.ts` captures immutable scoped Merkle manifests and supported interaction
serializers; `dependencies.ts` captures/compares immutable resource/action closures and external
node references; `restore.ts` prepares explicit whole-subtree plans and applies them atomically.
The same TS engine accepts high-level checkpoint/preview/apply commands through the existing
native opaque apply route. A checkpoint can supply any contained scope. Current placement and
sibling state survive; deleted roots need explicit insertion. Grouping, revision ancestry and
scoped source/previous history are separate metadata. Restores append history, never rewrite it.

`checkpoint.created` and `restore.applied` events retain stable typed `originalIntent` apart from
their derived sequence/hash/plan payloads. The one-request/one-event invariant remains intact.
Recovery validates the request index against full retained intent, raw and semantic blob hashes,
checkpoint creation state and restore provenance. The renderer reports compatibility resets
before commit and captures only fully applied revision-bound supported scalar state. Replay can
recover explicitly captured compatible values without resurrecting state deleted in between.
All transitive blob hashes cross native append for export indexing; Swift still owns authority
and opaque bytes only. Historical implementation mismatches are explicit read-only states.


`engine/branches.ts` projects scoped logical cursors independently of checkpoint containment
and chronological restore provenance. Restores/edits from history fork while retaining original
branch tips. `history.applied` and `branch.forked` retain stable original intent like checkpoints;
embedded Merkle before-images make restores undoable, including deleting a resurrected scope.
A retained edit becomes an explicit forward choice before another named checkpoint. Branch-tip
adoption stores its capture only on explicit Apply, using the same dependency/identity/placement rules.
Recovery replays branch transitions and validates before/source snapshots, logical edit links,
original requests and the materialized state; Swift remains an opaque authority/storage boundary.

`history/panel.ts` lives in the trusted mounted shell with its own CSS. Before/After uses inert
comparison DOM inside the opaque preview while the live keyed renderer stays mounted with its
private dirty state. Only Apply enters the native commit route. `history/preview.ts` provides one
stable element/bounds/selection channel for history and annotations, bound to the exact
frame, opaque origin and mount nonce. Selection stamps the actual applied revision and uses
frame-local CSS rectangles. Comparison revisions never replace the committed renderer cursor;
receipt-time prefix trimming and ordered IME catch-up retain their existing behavior. History
and legacy restore caches each retain at most 64 plans; expired tokens require fresh comparison.


Task6 review fix: pending edit lineage is tracked per restored scope independently of the
single document fork. Sibling edits cannot consume a different scope’s later retained edit.
Mutation lineage v2 binds that policy into its revision hash; v1 records keep their original
validation/hash algorithm. History request controls invalidate the reviewed Apply on change,
and the panel rechecks visible scope/policy/placement/target before accepting an async
comparison or submitting Apply. No planner/native authority or renderer state-policy bypass
is introduced by those UI checks.


Canvas feedback remains TS-owned in `engine/annotations.ts`, `engine/feedback.ts` and
`annotations/{panel,overlay}.ts`. `annotation.changed` and `feedback.sent` retain typed original
intent, immutable rendered subject revisions and frozen included threads through replay. Feedback
advances journal seq only. Geometry refreshes are separate from explicit selection changes.
Native `CanvasDelivery` owns bounded intent grants, durable opaque outbox and receipts; it has no
thread/reply/restore model. `CanvasAgentDelivery` binds actual project/agent/account/conversation
and supported native endpoints, with no general peer flush or terminal typing fallback. Attempt
state persists before RPC; ambiguous handoff remains uncertain and never blindly retries. Native
receipts do not advance journal clocks. See [CANVAS.md](CANVAS.md) for statuses, restart/disable
policy, export privacy, runtime boundaries and the windowless fake-channel WK target.

### Canvas comps for Flight Control v2

A comp is a canvas an intake owns (`CanvasControl.Registration.owner`, bound to the intake's UUID), not a tab's. The control socket has a fourth caller,
`ControlCaller.intakeRunner(UUID)`, verified statelessly from the persisted control secret (`ControlEnvironment.intakeRunnerToken`; Planning v2's P1 will put one in each runner's environment, nothing does yet);
`CanvasControl.authorize` lets an intake canvas be used only by that runner and by in-process callers (`appRequest`). TypeScript still owns every document
decision: the root's `screens`/`viewports` declaration is validated in `validateDocument` (`engine/screens.ts`) and frozen by root checkpoints;
`engine/export.ts` and `renderer/static.ts` turn one retained checkpoint into script-less pages plus its pinned kit bytes (`checkpoint.export`), and
`CanvasExportWriter`/`CanvasConfinedFolder` write that plan, confined to the caller's `--out` folder. `CanvasSnapshotter` rasterizes the exported pages in an
offscreen WKWebView after `CanvasLayoutProof` shows layout final (no `requestAnimationFrame`). `CanvasAttachmentModel` (modes `.readOnly`, `.edit`,
`.annotate`, limits enforced by `CanvasAttachmentPolicy` where commands are sent) sits under `CanvasAttachmentView`, which `VisualBlockView` embeds for a
comp revision (`CanvasCompBlock.swift`). `CanvasProvider` is the default-off rollout seam with legacy fallback. An intake canvas's comments leave through the
`intakeThread` outbox destination and `IntakeThreadInbox`, which the app installs as `IntakeCompInbox` (planning v2 P2b; see "Visual blocks", Comps).
See [CANVAS.md](CANVAS.md) "Flight Control v2 comps".

### Canvas acceptance gates and the measured limits of the engine

Task 11 changed no engine byte. It added the gates that say what the structure above does under fault, and measured where it is slow. The seams the gates use:
`CanvasStorage.beforeCommit` (a fault between the writes and COMMIT, where the second authority check also sits), `CanvasEngineCoordinator.processLost` (a lost or replaced
engine), `CanvasControl.delivery(forTesting:)` (the real delivery worker under a real controller), and an Objective-C level probe (`CanvasDelegateProbe.swift`) that records every
navigation-policy callback of the production delegates without editing them. The Node side builds its replay corpus with a writer that mirrors `CanvasEngine`'s commit with the engine's
own primitives (`Resources/Canvas/acceptance/corpus.ts`) and proves it equal to the engine at a size the engine can build.

The engine's cost, not Swift's, is the remaining limit. Before the Task 11 fix round a commit hashed the whole tree, `replay` retained the state of every revision, a snapshot carried the whole journal (and could block the 100th
commit), recovery had the 20 s command deadline, and a checkpoint, restore, annotation, feedback or fork replayed the whole history. Fix round 1 made recovery a paged single pass judged by progress, retained one document state per 32 events, made snapshots a compact
checked anchor, bounded one append's blob references, and made those commands validate against a fork of the validated journal (CANVAS.md, "Task 11 fix round 1"). What remains: every event costs O(nodes) to validate and hash (about 13 ms at 1,000 nodes), so recovery
is O(history x nodes): 134 s to 149 s for the 1,000-node, 10,000-event corpus in Node and 28 to 31 s for 1,510 events at 1,000 nodes in real WebKit, against a 2 s budget; and small documents are not exempt, since cost scales with history length as well as node count (60 nodes and 301
events took 2.8 s before the round). These are measurements on one machine each, not bounds. Native storage has a streaming archive export and paged journal reads (the transport stays one 4 MiB line), no importer and no collector, and
engine eviction by idleness does not exist; closing a canvas keeps its engine and its lease.
