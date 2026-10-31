# Current Canvas commands

Inside the originating Flight Deck tab:

```sh
flightdeck canvas create
flightdeck canvas status CANVAS_ID
flightdeck canvas open CANVAS_ID
```

Save the returned canvasId. Create boots offscreen; poll status at most 20 times, 250 ms
apart, until state is ready. Stop on disabled, failed, a permission refusal, or the deadline;
report the native failure rather than looping. Use status.engine.revision as baseRevision.
Initial scope/root node ID is root and branch ID is main. Outside a tab, create requires
--session ID for an existing originating tab; do not claim another tab's identity.

Apply one complete command (substitute the canvas ID and actual revision):

```sh
flightdeck canvas apply CANVAS_ID '{"eventId":"title-1","actorId":"producer","scopeId":"root","branchId":"main","baseRevision":"REVISION_FROM_STATUS","transactionId":"tx-1","operations":[{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"title","type":"text","props":{"text":"Hello"},"children":[]}}]}'
```

For subsequent edits retain stable node IDs. After a restore/fork, use the returned
`branchId` and `revision` for the next edit; `main` is only the initial branch.
`history.list` (in the checkpoint/history reference) also reports the current branch. Operations are insert(parentId,beforeId,node),
move(nodeId,parentId,beforeId), remove(nodeId), setProps(nodeId,set,unset), setType(nodeId,type),
and text(nodeId,text). Every intermediate operation must leave a valid document.
The built-in Apple-style kit adds semantic controls, lists/tables, window chrome,
and explicit macOS profiles; read [kit recipes](kit.md) when needed. Unknown components,
props and styles refuse rendering. Authored
strings are data; raw HTML, executable handlers, arbitrary navigation and project scripts
are unavailable. Compatible keyed controls retain private edits, focus/caret and scroll;
explicit value/checked/valueReset changes reset their values. Defaults preserve dirty edits.

```sh
flightdeck canvas stream CANVAS_ID < commands.ndjson
```

Each UTF-8 command must be a complete newline-terminated JSON line, at most 1 MiB. Stream
waits for a durable acknowledgment before reading the next line; it streams emitted commands,
not model reasoning. Keep original command bytes and a unique stable eventId per edit.
After an ambiguous response or engine_not_ready, poll status with the same bounded policy,
then retry the ORIGINAL command with its original eventId, baseRevision and content. Never
reuse the ID for changed content. A stale refusal on a genuinely new edit requires a fresh
status/revision and a new command ID. No hidden mutation queue exists during recovery.
A committed command can report renderer diagnostics: durability is not proof of display.
Do not blindly repeat an acknowledged edit because the preview refused it.

```sh
flightdeck canvas read CANVAS_ID > canvas-journal.json
flightdeck canvas export CANVAS_ID > canvas-export.json
```

Read returns registration plus a raw replay journal, not a reduced current document. Export
retains durable bytes. Save these to files and inspect only relevant bounded portions;
do not dump long history into model context. Status/read/export remain available when disabled,
subject to caller scope/ownership. Closing/reopening retains the writer and authored history;
engine recovery replays committed state, not uncaptured private keystrokes.

For durable comments and explicit user-authorized inbox delivery, read [feedback](feedback.md).
For checkpoints and whole-subtree restore, read [checkpoints](checkpoints.md). Those typed
commands use this same `canvas apply` route. Preview is read-only; applying requires its exact
request and plan hash. A restore appends history and retains later checkpoints.

Claude adopted tabs receive a safe deferred /reload-plugins when active and idle. Current
Codex shared-daemon tabs refresh their account skill cache natively without starting a turn.
If an older independent Codex terminal still misses the skill, open a new tab or restart it
when convenient; do not kill sessions or restart a daemon to force discovery.
