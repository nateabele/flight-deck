# Provenance: `fd-abduco`

`fd-abduco` is a Flight Deck fork of [abduco](https://github.com/martanne/abduco),
Marc André Tanner's terminal session manager. It is vendored in-tree as editable
source (not a git submodule) so it can grow an output-replay buffer for detached
Flight Deck sessions (see the phase-1 spec/plan under
`docs/superpowers/specs/2026-09-03-detached-session-persistence-design.md` and
`docs/superpowers/plans/2026-09-03-detached-session-persistence-phase1-fork.md`).

## Pinned upstream commit

- Repository: `https://github.com/martanne/abduco`
- Tag: `v0.6`
- Commit: `e76729a2df45ecabe72a423e925ed876f66235d6`

The `v0.6` tag was used (not `master`) because it builds cleanly on macOS once
given the same compiler flags as upstream's own `Makefile`
(`-std=c99 -D_POSIX_C_SOURCE=200809L -D_XOPEN_SOURCE=700 -D_DARWIN_C_SOURCE`);
there was no need to fall back to a newer commit.

## Files copied

| Vendored file       | Upstream source     | Notes |
|----------------------|----------------------|-------|
| `abduco.c`            | `abduco.c`           | Unmodified body; Flight Deck provenance header prepended, ISC notice retained verbatim. |
| `client.c`            | `client.c`           | Same. Inlined into `abduco.c` via `#include "client.c"` — not compiled separately. |
| `server.c`            | `server.c`           | Same. Inlined into `abduco.c` via `#include "server.c"` — not compiled separately. |
| `debug.c`             | `debug.c`             | Same. Inlined into `abduco.c` via `#include "debug.c"` — not compiled separately. |
| `config.h`            | `config.def.h`        | Renamed per Task 1 brief. `VERSION` and `ABDUCO_CMD` edited to identify this fork (see below); `socket_dirs` table left as upstream default (unused for explicit paths — see below). |
| `forkpty-aix.c`       | `forkpty-aix.c`       | Copied for source fidelity; not built by `scripts/build-fd-abduco.sh` (AIX-only, guarded by `#if defined(_AIX)` in `abduco.c`). |
| `forkpty-sunos.c`     | `forkpty-sunos.c`     | Copied for source fidelity; not built (Solaris-only, guarded by `#elif defined(__sun)`). |
| `LICENSE`             | `LICENSE`             | Verbatim. |

Not vendored: upstream's `Makefile`, `configure`, `abduco.1`, `README.md`,
`testsuite.sh`, `contrib/` — Flight Deck has its own build script
(`scripts/build-fd-abduco.sh`) and test harness (`Tests/fd-abduco/`).

## `abduco.c` inlines the rest of the translation unit

`abduco.c` does `#include "debug.c"`, `#include "client.c"`, `#include "server.c"`
directly (confirmed by reading the source), so the whole program is one
translation unit. `scripts/build-fd-abduco.sh` therefore compiles only
`abduco.c` — compiling `client.c`/`server.c`/`debug.c` separately would
double-define every symbol in them.

## Compiler flags needed beyond a bare `cc abduco.c`

Verified empirically on this macOS host:

- `-D_POSIX_C_SOURCE=200809L -D_XOPEN_SOURCE=700` are required (upstream's
  `Makefile` always passes them) but on their own are *too* strict on macOS:
  building with only those two defined fails with `use of undeclared identifier
  'SIGWINCH'` / `'VLNEXT'`.
- `-D_DARWIN_C_SOURCE` is additionally required on macOS to re-expose
  `SIGWINCH`/`VLNEXT` (and other BSD/Darwin extensions) under those POSIX/XOPEN
  strict-conformance defines. This matches Task 1 decision #3.
- `VERSION` is **not** defined in `config.h`/`config.def.h` upstream — it's
  injected by upstream's `Makefile` as `-DVERSION=\"0.6\"`. Since Flight Deck
  doesn't use that Makefile, `VERSION` is instead `#define`d directly in the
  vendored `config.h` (`"fd-abduco-0.6"`), so the binary self-identifies via
  `fd-abduco -v` without needing an extra build-script define.
- `-DNDEBUG` is required to get upstream's quiet/production behavior; without
  it, `debug.c`'s `debug()`/`print_packet()` are compiled to real functions
  that spam every packet exchange to stderr (this is upstream's own guard,
  see `debug.c`'s `#ifdef NDEBUG`).
- `-lutil` is required to link `forkpty`/`openpty` on macOS.

## Explicit socket path: confirmed to already work verbatim (decision #2)

Read `set_socket_name()` in `abduco.c` in full. It has three branches keyed on
the session-name argument:

1. `name[0] == '/'` (absolute path) → `sockaddr->sun_path` is set to `name`
   **verbatim**, via `strncpy`. No `socket_dirs` lookup, no hostname suffix.
2. `name[0] == '.'` followed by `.` or `/` (relative path with a leading
   `./` or `../`) → resolved against `getcwd()` and used as-is (also bypasses
   `socket_dirs`).
3. Anything else (a bare session name) → resolved via `create_socket_dir()`
   against the `socket_dirs` table in `config.h`, with the hostname appended.

This is upstream's existing, unmodified behavior — also documented in
`abduco.1`: *"However if a given session name represents either a relative or
absolute path it is used unmodified."* **No code change was needed** to honor
an explicit `-c /absolute/path.sock -- cmd` verbatim; `config.h`'s
`socket_dirs` table is simply never consulted for such an argument. Confirmed
empirically: creating a session with `fd-abduco -n /tmp/abdtest3.XXXXXX.sock
sh -c 'sleep 5'` produces a socket at that exact path, and `fd-abduco -l`
(which only scans `socket_dirs`) does **not** list it — proving the explicit
path bypasses `socket_dirs` entirely, as Phase 2 requires.

## CLI note: no `--` separator

Unlike `getopt`-based tools that support a `--` end-of-options marker, abduco's
own argument grammar (confirmed in `abduco.c`'s `main()`) is
`abduco [-a|-A|-c|-n] [-r] [-l] [-f] [-e detachkey] name command [args...]` —
after `getopt()` consumes the flags, the *first* remaining positional argument
is the session name and everything after that is the command argv, taken
literally. Passing a literal `--` (as in `fd-abduco -c sock -- sh -c '...'`)
makes `--` itself `argv[0]` of the command, which fails with
`server-execvp: --: No such file or directory`. `Tests/fd-abduco/baseline_smoke.sh`
in this tree invokes it correctly as `fd-abduco -n "$SOCK" sh -c '...'` (no `--`).

## `-c` vs `-n`

`-c` creates **and immediately attaches** to a session in the foreground
(blocking, driving the terminal); `-n` creates a session **without** attaching
— the server daemonizes via the standard double-fork and detaches
immediately, which is the "detached session" behavior Flight Deck needs. The
baseline smoke test uses `-n`.

## Fork-delta log

### 2026-11-14: the daemon never blocks on the pty either (`server.c`, `abduco.c`, `client.c`)

Found in review of the two entries below, and reproduced. Past `server_backlog_limit()` the
daemon stops reading the pty, so a child like claude, whose tty writes block, stops reading
its input. The daemon still read client input and wrote it to the pty with `write_all` on a
blocking master. About 2 KiB filled the child's input queue and the daemon sat in `write()`
for good: reading the pty, the one thing that could unblock the child, was what it could no
longer do. It stayed wedged after the stuck client was killed. Upstream never read input while
it was stuck on a client, so it recovered.

- **The pty master is non-blocking, and client input has its own queue** (`Server.pty_in`,
  `server_write_pty`, `server_flush_pty`). It is written as the pty takes it, and the main loop
  waits for the pty to be writable while input is pending. Client sockets are read only while
  less than 1 MiB is waiting (`SERVER_PTY_INPUT_MAX`), and always once the child has exited, so
  the `MSG_EXIT` echo gets through. While the pty keeps up, packets that arrive apart are
  written apart, so a paste and a Return two seconds later still reach the child as two
  reads. This also removes upstream's own deadlock, in which a child in a long blocking write
  wedged the daemon as soon as input arrived.
- **Queues are a `ByteQueue`, and big buffers come from `mmap`.** macOS malloc kept a freed
  large block dirty: with the queue malloc'd and already freed, a daemon that had sent one 4 MB
  replay stayed 6 MB larger in `footprint(1)` after the client left (`MALLOC_LARGE (empty)` in
  `vmmap`), and `malloc_zone_pressure_relief()` did not purge it. Buffers over 64 KiB are
  mapped and unmapped when they drain: +160 KB after the same replay, against +6 MB. A replay
  reserves its whole size at once, and the spent prefix is reclaimed only once it is half the
  buffer, so a queue that sits near capacity is not copied whole on every append.
- **The client waits for room to send a resize.** Its write set was built before the resize
  was queued, so a resize that met a full socket waited for the next keystroke or daemon
  output.

`Tests/fd-abduco/run_backlog_recovery_test.sh` builds the wedge (a client that never reads, a
child that writes 512-byte blocks and reads stdin only between them, 64 KiB typed by a second
client), kills the stuck client, and requires every byte at the child and a replay for a new
attach. The previous commit fails it (8 KiB typed, 0 received, 0 replayed).

### 2026-11-14: the attach client queues its input too (`client.c`, `abduco.c`)

The client sends through the same queue as the daemon (`queue_packet`/`queue_flush`) and
always reads the daemon's socket, whatever it has waiting to send. It flushes the queue when
`pselect` reports the socket writable, stops reading stdin while more than 1 MiB is waiting
(the tty holds the rest), and waits up to about a second for the queue to drain before it
closes after `MSG_EXIT` or `MSG_DETACH`. `send_packet` is gone; `queue_packet` keeps its guard
against a packet larger than `Packet`.

This is the half a new build delivers at once. A daemon outlives every app update, so each tab
open at the update keeps the old daemon, which still writes its replay without reading. With
upstream's client, input arriving during that replay (a phone prompt, or ghostty answering a
query in the replayed history) filled both socket buffers. The client then blocked in
`write_all`, stopped draining the replay, and the pair spun at full CPU for good. Tab
274366EE's pair did exactly that after the 18:30 swap on 2026-11-14 (both processes sampled
inside `write_all`) and again after the 19:07 one (the new client sampled there, the daemon at
93% CPU). With this client the replay drains, and the old daemon reads the
input when it ends. The input still waits for an old daemon's replay; only the new daemon
forwards it during one.

`Tests/fd-abduco/run_client_keeps_reading_test.sh` runs the real client against a fake daemon
that writes replay for 3 s without reading while 64 KiB of input arrives. The previous client
deadlocks it; this one keeps reading and delivers all of the input.

### 2026-11-14: per-client send queue (`abduco.c`, `server.c`)

The daemon no longer sends to a client with `write_all`. Each `Client` carries a queue of
whole packets (`queue_packet`), and `queue_flush` writes what the socket takes now and stops at
`EAGAIN`. The main loop puts a client with a backlog in `writefds` and flushes it when `select`
says it is writable. Client input and the pty are read on every pass, backlog or not.

Upstream's `write_all` spins on `EAGAIN` and returns only when the last byte is out. So one
slow client stopped the whole daemon: it did not read client input and did not read the pty.
That was harmless while replies were small. The attach replay is up to the whole ring, 4 MiB
by default, and a release swap re-attaches every tab at once, so a slow surface held the daemon
for minutes. A phone prompt typed in that window (Ctrl+U, paste, and Return two seconds later)
reached claude as one chunk when the replay ended, and claude folded the Return into the text.
When the client was blocked sending to the daemon at the same time, neither side read again,
and both spun at full CPU until the tab was torn down.

Three details keep the change safe:

- **One packet per `write()`.** `recv_packet` gives up on a body that has not fully arrived.
  A write no larger than `SO_SNDLOWAT` is all-or-nothing on a non-blocking `AF_UNIX` stream,
  and a packet (at most 1040 bytes) is under macOS's default mark of 2048, so packets stay
  whole on the wire, as they did when `write_all` wrote each in one call. `server_accept_client`
  pins the mark at `sizeof(Packet)`.
- **`MSG_EXIT` is queued once per client** (`exit_queued`). Upstream resent it on every pass,
  which was harmless only while each send blocked.
- **A runaway backlog stops the pty, as upstream did.** Past the ring budget plus 1/16 plus
  16 MiB, the daemon stops reading the pty until the client catches up, so a client that
  never reads cannot grow its queue without bound. Below that, a client draining a replay
  does not slow the child down.

`Tests/fd-abduco/run_input_during_replay_test.sh` attaches without reading a 2 MB replay and
types a line, then 64 KiB. Both fail on the previous daemon (the line never arrives; the bulk
input stalls after 7168 bytes) and pass here with the replay intact.
`Tests/fd-abduco/run_exit_test.sh` pins that the real client still hears the child's exit.

### 2026-09-20: no alternate screen buffer on attach (`client.c`)

`client_setup_terminal` no longer emits `\033[?1049h\033[H`, and
`client_restore_terminal` emits the matching `\033[?25h` unconditionally
instead of only on the way out of the alternate buffer. Set
`FD_ABDUCO_ALT_SCREEN=1` to restore upstream behavior; Flight Deck never sets
it.

Upstream enters the alternate buffer so that detaching restores whatever the
user's shell had on screen before they attached. That is the right trade for a
multiplexer you attach to from an existing terminal. It is the wrong one here:
Flight Deck's attach client owns its ghostty surface for the tab's entire life,
there is no prior screen to put back, and the switch therefore never gets
undone. Every tab lived on the alternate screen permanently, which cost two
things:

1. **No scrollback.** The alternate screen has none, so a session's own history
   was simply unreachable — two-finger scroll had nothing to scroll.
2. **Scroll became arrow keys.** With no scrollback to move and no mouse
   reporting active, ghostty converts wheel events into cursor-key presses
   (DEC private mode 1007, "alternate scroll", default ON — see `mouseScroll`
   in `vendor/ghostty/src/Surface.zig`, which fires on exactly alt-screen +
   `mouse_event == .none` + 1007). Claude Code's composer binds Up/Down to
   prompt-history recall, so every scroll gesture walked the user backwards
   through previously submitted prompts.

That combination was the "scrolling scrolls my prompt history" bug. It
presented as intermittent — some tabs fine, some not, and a working tab
breaking after being switched away from and back — because leaving the
alternate screen again depended entirely on whether a stray `\033[?1049l`
happened to appear later in the attach stream: from a pager that had exited
somewhere in the replayed history, or (after 2026-09-18) from the mode preamble
when 1049 was in the tracked table. A re-attach re-entered the alternate screen
every time, which is why switching back to a tab could break it.

Diagnosed by attaching read-only (`-r -a`) to ten live sessions and diffing
their attach streams: eight arrived on the alternate screen, two — the ones
carrying a matching `1049l` — did not. `Tests/fd-abduco/run_alt_screen_test.sh`
pins both directions, including that a session genuinely inside a full-screen
app still gets the alternate screen as it should.

### 2026-09-18: DEC private mode tracking + reattach preamble (`fd_outlog.c`/`.h`, `server.c`)

Extends the `FdOutlog` per-byte CSI scanner (added earlier to drop
terminal-capability *query* sequences on reattach) to also track the
last-seen set/reset state of every DEC private mode (`CSI ? Pm h` /
`CSI ? Pm l`, including multi-param forms like `CSI ?1000;1006h`) it sees
flow through the pty stream — mouse tracking, alternate-scroll, alt-screen,
bracketed paste, cursor keys, whichever ones a given program happens to set,
generically, at no extra parsing cost beyond the grammar the scanner already
walks for the query-drop logic. Unlike the query-drop path, these bytes are
**not** dropped — a mode set/reset is real program behavior, not a stale
query — they're classified in `csi_is_private_mode()`/tracked in
`track_private_modes()` on the way through, into a small growable
`FdOutlogMode` table on `FdOutlog` (`fd_outlog.c`/`.h`).

Motivation: `FdOutlog.data` is a *bounded* ring (default 4 MiB, configurable).
A program's one-time "enable mouse tracking" escape sequence, sent once at
startup, ages out of that ring in any long-running session, so a rebuilt
terminal surface reattaching later never re-learns the mode was on — this is
exactly the "two-finger scroll turns into arrow keys after sleep/wake" bug
the mode table fixes. `fd_outlog_preamble_size()`/`fd_outlog_preamble()`
synthesize a preamble that unconditionally re-asserts every tracked mode's
*current* value; `server.c`'s `MSG_RESIZE` first-attach block
(`server_send_content()`) sends it as its own `MSG_CONTENT` packet
immediately before the existing history replay. This is idempotent: if a
mode's own set/reset bytes are still inside the replay window, the preamble
duplicates them harmlessly; once they've aged out, the preamble is what
restores the mode.

Scope is deliberately narrow, per the reported bug: only *private*
(`CSI ? ... h/l`) modes are tracked — non-private ANSI modes (`CSI Pm h/l`,
no `?`) aren't implicated and go untouched. DECRQM (`CSI ? Pm $p`, a mode
*query*, not a set/reset) is unaffected — it already flows through the
scanner unclassified, same as before this change.

Known limitation: `CSI ? Pm s` (XTSAVE) / `CSI ? Pm r` (XTRESTORE) — saving
and later restoring a private mode's state via those sequences, rather than
setting/resetting it directly with `h`/`l` — aren't recognized by
`csi_is_private_mode()`, so a program that relies on them can desync the
tracked table from the terminal's real state. This is believed rare in
practice: mode 1049 (the alt-screen mode, by far the dominant real-world
case this tracker exists to fix) is set/reset with `h`/`l` directly, not
saved/restored. Documented as a known limitation rather than fixed now.

Test coverage: `Tests/fd-abduco/test_outlog_modes.c` (unit-level: a mode set
sequence pushed out of the trim budget by filler bytes, a set-then-reset,
and a multi-param sequence, plus DECRQM/non-private-mode/no-modes-seen
negative cases) and `Tests/fd-abduco/run_mode_preamble_test.sh`
(protocol-level: a live session sets mode 1000 and prints a marker, both get
trimmed by a small budget, and a client attaching afterward still receives
the mode via the preamble even though neither the original bytes nor the
marker are present in history anymore).

**Follow-up fix (same day):** `track_private_modes()`'s digit accumulation
(`val = val * 10 + digit`) had no bound beyond `FD_OUTLOG_PEND_CAP` (32 bytes
for the whole escape sequence), so a private-mode parameter with ~10+ digits
signed-integer-overflowed a 32-bit `int` (confirmed with
`-fsanitize=undefined` on input `\x1b[?3217300869h`). Fixed by capping
accumulation at `FD_OUTLOG_MODE_MAX` (999999 — no real DEC private mode is
anywhere near that large): once a parameter's running value exceeds it,
further digits are still consumed (to stay in sync with the rest of the
sequence) but no longer folded into `val`, so `val` can never exceed
`FD_OUTLOG_MODE_MAX * 10 + 9`, nowhere near overflow, regardless of how many
digits follow; such an oversized parameter is dropped rather than tracked
(it's adversarial/corrupted input, not a real mode number). Covered by a new
case 9 in `test_outlog_modes.c` using the reviewer's exact reproducer.

**Second follow-up fix (final review):** the `FdOutlogMode` table itself had
no cap, unlike the byte ring — the reviewer measured ~200,000 distinct mode
numbers (reachable in ~1.8 MiB of crafted pty input, well within a session's
normal output budget) building a 2 MiB table, a 5.2s CPU parse, and a
~1.9 MiB preamble resent on *every* reattach. Fixed by capping the table at
`FD_OUTLOG_MODE_CAP` (256 — far above any real program's distinct-mode
count) in `track_mode()`: existing entries still update in place past the
cap (a session using fewer than 256 distinct modes is unaffected), only
*new* mode numbers beyond it are dropped. Covered by a new case 10 in
`test_outlog_modes.c`. Separately, `FD_OUTLOG_MODE_MAX`'s bound-before-multiply
check in `track_private_modes()` was tightened from `val <= FD_OUTLOG_MODE_MAX`
to `val < FD_OUTLOG_MODE_MAX / 10`, closing an off-by-one that let a 7-digit
value (up to 9,999,999) through before tripping — cosmetic (structurally safe
either way) but now the cutoff actually matches the documented ~999999
ceiling. And `server_send_content()`'s chunking loop now bails out on the
first failed `server_send_packet()` instead of continuing to write to a
now-dead socket; the pre-existing history-replay loop right below it (which
open-coded the identical chunking logic, with the identical gap) now just
calls `server_send_content()` instead of duplicating it.
