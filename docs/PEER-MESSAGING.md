# Cross-tab peer messaging

Flight Deck bundles `flightdeck-peer`, a Foundation-only native socket helper. It
runs no model, Node runtime, shell-command evaluator, or status polling loop. One
helper supplies each non-Claude tab's verified PID identity. Claude tabs keep their
real native inbox; a private, unadvertised relay is created only if a Claude tab
uses Flight Deck's CLI/MCP instead of native SendMessage.

## Use

Inside an agent tab:

```sh
flightdeck peer ask "Standard Library" 'Which gap-report sections does your spec cover?'
flightdeck peer send "The Plan" 'U14 done; report in reports/u14.md.'
flightdeck peer list
flightdeck peer receive --after 0
```

A target is the tab's exact title; tab ids, native conversation UUIDs and `uds:` addresses
also work. Prefer the tab id only when titles collide. `peer list` prints `id` (the tab id,
the same handle `flightdeck ls --json` prints) beside `tabId` and `sessionId`.

`ask` is the one-call question. The app sends the question with a note naming the asker's
tab id, holds the CLI's request open (110 s by default, `--timeout` up to 3600), and
returns `{"status":"replied","from":…,"reply":…}` when the answer comes. It catches the
answer on both routes a peer replies by: a `flightdeck peer send` that names the asking tab
is returned to the waiting call instead of being delivered, and a native `SendMessage` to
the asker's relay address is taken off the relay before it would be forwarded into the tab.
A caught answer is not delivered a second time. On timeout the call prints
`{"status":"no_reply"}` and exits 1, and nothing is held back: a late answer reaches the tab
as an ordinary peer message. If the CLI process is killed before its own timeout (a Bash
tool limit shorter than `--timeout`), an answer caught in that window is returned to a
closed socket; the relay journal still holds an answer that came by the native route.

A reply to a plain `send` wakes the sending tab by itself (Claude's native inbox, or the
relay's forwarding). `receive` reads only the Flight Deck relay's journal, which a Claude
tab's native inbox never passes through, so polling it for a reply does not work. A native
`uds:` reply address works as a target. The sender comes from the tab's existing authenticated
control token, not text supplied by the model. From a human shell, use `--from TAB_UUID` to
select a sending tab.

Claude can continue to use native `ListAgents` and `SendMessage`; non-Claude Flight
Deck tabs appear as native peers. Other agents use the CLI. A bundled Claude skill
and an additive, managed Codex skill explain the interface. Edited or deliberately
deleted user copies of the Codex skill are never overwritten.

`flightdeck peer mcp` optionally exposes `ListAgents`, `SendMessage`, and
`ReceiveMessages` over MCP stdio. It uses the same authenticated local control
socket and runs no additional bridge daemon. Configure it in a client that can
launch Flight Deck's bundled `flightdeck` executable. Existing agents can use the
CLI without reloading MCP configuration.

## Delivery and permissions

`sent` with `"confirmed":true` means that the receiving helper has the whole message in its
journal, not that a model read the message, completed a task, or started a turn. The receiver
says so on the connection the message came on (`peer_taken`), and the sender keeps that
connection open until then. Other things can happen:

- **The receiver refuses it** (`peer_refused`): 32 connections are open, 100 messages already wait
  for approval, a person denied this message, the journal cannot be written. The send fails with
  the reason, exit 1. Only a short code goes over the socket, and the sender says it in its own
  words (`PeerRefusal`): any program of this user can listen at an address, and its text would
  reach an agent as Flight Deck's. A refused message is not remembered and can be sent again,
  except one that a person denied.
- **Nothing confirms it** within 6 s, or the receiver closes without a word. The send ends as
  "outcome unknown", exit 3. The message can still arrive: the connection stays open for another
  30 s, and a receiver that had accepted it reads it whenever it wakes, also after that.
- **Claude's own inbox** confirms nothing: it reads the message and closes the same way whether it
  took the message or dropped it (observed with Claude Code 2.1.348). So a send to it ends when the
  message is written, and the answer says `"confirmed":false` with a note. The helper tells the two
  apart by the process that listens, and never writes to a program that is not a helper.
- **The message answers a waiting `ask`.** It goes to that call and through no inbox, so the answer
  has `"answered"` and no `"confirmed"`.

### Sending the same message again

An identical send within 2 minutes of one that was `sent` is not delivered again and comes back
with `"duplicate":true`. After "outcome unknown" it goes out again under the same message id, and
it stays unknown until one is confirmed or 2 minutes pass: a repeat that fails says nothing about
the first.

That makes a repeat safe in one case, and the error text says so only then: a `send` to a helper,
where the app could keep the ids. The app makes the id; a command cannot know that it repeats an
earlier one. It keeps the ids of an unknown send in `sends.json` (with `sends.lock`) in its peer
state folder, so the same command after a quit, a crash or an install goes out under them too. A
helper takes an id once, and its own journal remembers it across its restarts.

The promise does not hold, and the text then says that the message can arrive twice, when:
- the target is a Claude tab: its inbox forgets an id (2.1.348 dropped a repeat after 4 s and took
  one after 114 s);
- the app could not write `sends.json`, or could not take `sends.lock` within a few tries because
  another process holds it (the app never waits for it: it logs one line and goes on without the
  journal, and uses it again when the lock is free);
- the app went away while the command waited ("Flight Deck closed the connection"): the ids are
  written when the send ends unknown, so one that was cut off has none;
- more than 2 minutes have passed;
- it is an `ask`, which has no such guard.

In all of these look at the target's timeline first.

### A helper and its app

A helper ends when its app ends, by a quit, a crash or an install. It watches the app's process,
the app stops it on a quit, and no tab inherits its pipes. One helper at a time has a tab's journal
(`lock` beside it).

In helpers from before this change the tabs inherited the pipes, so a helper could live on for as
long as a tab did, confirm messages that nobody handed on, and write the journal that a new helper
used. At its start the app stops such a helper when it is certainly its own (`PeerOrphans`): this user's, its
parent gone, its tab in this app's state folder and its socket in this app's socket folder. It
leaves every other one alone and logs why.

A helper from before this change confirms nothing, so a send to one arrives but ends as "outcome
unknown". One that sends still closes at once; if the receiver is too late to identify it, the
message is lost. Claude's `SendMessage` keeps its connection open until the receiver closes
(observed for a receipt), but gives up after some seconds. Every connection that is dropped gives
one line in the app's log (category `peer`) with the reason, never with what was in it.

Inbox events have durable cursors. Native
held/denied/expired/released receipts and idle subscriptions retain their meanings.
An idle notice is not a successful task result.

Claude's native endpoint receives native frames. Other endpoints forward explicitly
labeled peer input through the agent's draft-preserving, dialog-aware text adapter.
Queued input stays pending until the store emits `promptTyped`. Queue expiry is
recorded as `host_failed`; the message remains readable in the durable inbox.
This is not exactly-once model execution: a crash after terminal submit but before
acknowledgement can replay input. Deduplicate logical requests by message ID.

Permission classes come from resolved launch options, not a model argument.
Prompting/bypass mismatches are held for a human decision in a Flight Deck sheet;
Deny is the default. Held bodies never enter agent-facing inbox results. No agent
tool or `peer` CLI subcommand approves a hold or changes inbound policy. Peer input
is never user consent. Claude retains its own native approval UI. Unspecified
options are conservatively prompting; custom permission overrides outside Flight
Deck's launch options can therefore require a human approval. Messaging never
relaxes execution permissions.

The existing Command Line scope applies: cross-tab sends need full scope; read-only
and own-session scopes cannot send to other tabs. Plain shell tabs can use the CLI
but do not autonomously consume or answer messages.

## Lifecycle, storage, and updates

The app starts helpers, sends event-driven title/status changes over private pipes,
and stops them when a tab closes. Pipe EOF stops them after an app crash. Restored
tabs republish under new helper PIDs, retaining the stable tab UUID and inbox.

Endpoints use mode-0600 `/tmp/cc-socks/<pid>.sock` sockets in a mode-0700 directory.
Registry records and keys are published into configured Claude account `sessions`
directories. Process-start fingerprints use UTC. Keys never enter journals.
Private journals live under the app state root at `peers/<tab-uuid>/events.jsonl`.
Debug uses an isolated registry/socket root and never installs skills into real
account homes.

Updates ship with Flight Deck: CLI, helper, protocol, and app service are built and
signed together. No separate npm install or bridge updater is needed. Follow the
ordinary verified Release swap and backup procedure; never launch another app
against the live state directory for testing. The standalone `claude-peer` package
remains usable outside Flight Deck, but do not run its daemon for a tab already
served by the built-in helper.

## Verification

- Remote `PeerMessagingTests`, `PeerCLIArgumentsTests`, and
  `PeerMessagingLoopbackTests` exercise framing, scope, real app/helper/socket
  routing, draft preservation, permission-dialog protection, and tab cleanup.
- `PeerSendConfirmationTests` and `PeerOutboxTests` hold what "sent" promises: a busy, full,
  stopped or killed receiver. `PEER_LOSS_LONG=1` adds the long runs.
- `node Tests/peer-send-loss.mjs pair|fan|cross|latency SENDER_HELPER [RECEIVER_HELPER]` counts
  what is reported as sent against what arrives, for any two builds of the helper.
- `node Tests/peer-native.mjs PATH_TO_HELPER` uses temporary registries for native
  authentication, holds, receipts, idle controls, restart recovery, duplicate
  suppression, sender-PID checks, and cleanup.
- `node Tests/peer-footprint.mjs PATH_TO_HELPER 32` measures settled idle RSS/CPU
  and catches simultaneous shared-directory startup races.
- `node Tests/peer-claude-interop.mjs PATH_TO_HELPER DEDICATED_CLAUDE_TAB_UUID`
  is an opt-in real-model test. Create and close the dedicated tab with `flightdeck`;
  never point the test at someone's working conversation.

Measured 2026-10-23 UTC: 32 helpers averaged 8.52 MiB RSS each (272.70 MiB summed
RSS, which double-counts shared pages), with zero CPU seconds across a ten-second
settled-idle sample. Native discovery, bidirectional messaging, and correlated idle
notices were verified against installed Claude Code 2.1.309.
