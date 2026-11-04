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
An ID is never reused after `remove`/`del`. A checkpoint restore (rollback) is different: it frees the IDs it
removes, so after restoring to a base checkpoint a retry may insert the same IDs again, unless a checkpoint,
annotation or sent comment still names one (see the checkpoint reference).
The built-in Apple-style kit adds semantic controls, lists/tables, window chrome,
and explicit macOS profiles; read [kit recipes](kit.md) when needed. Unknown components,
props and styles refuse rendering. Authored
strings are data; executable handlers and arbitrary navigation are unavailable. Markup goes in a
ManagedHTML node (script-less), and project code runs only in the isolated adapter ([project](project.md)). Compatible keyed controls retain private edits, focus/caret and scroll;
explicit value/checked/valueReset changes reset their values. Defaults preserve dirty edits.

## Stream many small edits

```sh
flightdeck canvas stream CANVAS_ID <<'EOF'
{"id":"hdr-1","ops":[{"op":"add","to":"root","id":"title","type":"Text","props":{"text":"Settings","style":"title"}}]}
{"id":"hdr-2","ops":[{"op":"set","id":"title","props":{"text":"Account settings"}}]}
EOF
```

Send one JSON object per line, each ended by a newline. Each record is its own transaction.
The app commits it durably and renders it before it reads the next one. A record counts only
once its newline arrives: a partial line, or a split UTF-8 character, never changes the canvas.
Each line of output reports one record:

- `committed`, with `firstSeq`, `lastSeq`, `revision`, `duplicate` and `rendered`.
- `rejected`: it never reached the engine. Codes are `invalid_json`, `invalid_utf8`,
  `invalid_record`, `invalid_compact`, `empty_line`, `oversized` and `incomplete`.
- `refused`: the engine said no, with its code and message.

Valid records before and after a rejected one still apply. The exit status is 1 if any record
was rejected, refused or halted the stream. A record is at most 1 MiB.

A compact record is `{"id":ID,"ops":[...]}`. The `id` is the event ID. Keep it unique and stable
per edit. The app fills in the envelope: actor `producer`, scope `root`, the current branch and
the base revision. Do not repeat revisions. The base is the revision your last record produced.

| op | fields |
|---|---|
| add | `to` (parent), `id`, `type`, `props`, `kids` (nested nodes, or a string for a text node), `before` |
| set | `id`, `props` (to set), `unset` (names to remove). This is a one-node delta |
| text | `id`, `text`, for a `text` node |
| move | `id`, `to`, `before` |
| del | `id` |
| type | `id`, `type` |

A string kid becomes a `text` node with the ID `PARENT~INDEX`. Optional record fields are `scope`
(a subtree ID), `actor`, and `at` (an expected base revision; a mismatch is refused). A full
engine command on a line is still accepted and passed through unchanged.

If another writer commits between your records, the next record is refused as `stale` and the
stream halts. Later lines print `halted`, and nothing more is read. Open a new stream and resend
from the first record that was not `committed`, with the same IDs. The new stream starts from
the current head. It never rebases for you. A record that was already committed answers
`duplicate: true` with its original sequence, so resending is safe. Reusing an ID with different
content is refused as `duplicate`.

The stream waits for each reply before it reads more input. The app takes up to 8 commits per
round trip and holds nothing beyond that. If the stream is cut, the unfinished record is dropped
and committed records stay. After `engine_not_ready` or a timeout, poll status with the bounded
policy above, then resend the original records with their original IDs.

To build a whole screen with visible progress, send it once as a `stages` record:

```json
{"id":"screen-1","stages":{"to":"root","tree":{"id":"win","type":"VStack","props":{"gap":8},"kids":[{"id":"title","type":"Text","props":{"text":"Settings","style":"title"}},{"id":"save","type":"Button","props":{"title":"Save","role":"default"}}]}}}
```

The app splits the tree into three stages and commits each as small records, so the canvas
shows the skeleton first (containers with layout props), then content (labels, values), then
polish (`style`, `role`, `appearance`, `accent`, `disabled`). Results carry `stage`. Record IDs
are `ID-skeleton-N`, `ID-content-N` and `ID-polish-N`, so sending the same line again is a safe
retry. A tree has at most 512 nodes; `polishBatch` (1 to 32) sets how many nodes one polish
record covers. Streaming begins when your tool call runs, not while the model is still thinking.
A committed record can report renderer diagnostics: durable is not the same as displayed.

```sh
flightdeck canvas read CANVAS_ID > canvas-journal.json            # first page; page.nextAfter names the next --after
flightdeck canvas read CANVAS_ID --after SEQ --limit 50
flightdeck canvas export CANVAS_ID --out DIR                      # DIR/canvas-ID.archive.json, however large
```

Read returns registration plus a page of the raw journal (at most about 1.5 MB per reply), not a
reduced current document; repeat with `--after page.nextAfter` until it is null. `export` without
`--out` returns the archive in the reply only while it is small (`export_too_large` says so); `--out`
writes the same durable bytes to a file. There is no command that restores an archive. Save these to files and inspect only relevant bounded portions;
do not dump long history into model context. Status/read/export remain available when disabled,
subject to caller scope/ownership. Closing/reopening retains the writer and authored history;
engine recovery replays committed state, not uncaptured private keystrokes.

For project tokens, components, adapters and HTML escape hatches, read [project](project.md).
For durable comments and explicit user-authorized inbox delivery, read [feedback](feedback.md).
For checkpoints and whole-subtree restore, read [checkpoints](checkpoints.md). Those typed
commands use this same `canvas apply` route. Preview is read-only; applying requires its exact
request and plan hash. A restore appends history and retains later checkpoints.

Claude adopted tabs receive a safe deferred /reload-plugins when active and idle. Current
Codex shared-daemon tabs refresh their account skill cache natively without starting a turn.
If an older independent Codex terminal still misses the skill, open a new tab or restart it
when convenient; do not kill sessions or restart a daemon to force discovery.

## Comps: screens, viewports, export and snapshots

A comp for a Flight Control plan is one canvas per visual, owned by the intake (made by `flightdeck canvas create --intake UUID --visual ID`,
the same canvas every time). Declare what it shows in the root's props, after the screen nodes exist:

```json
{"op":"setProps","nodeId":"root","set":{"screens":[{"id":"home","label":"Home"}],"viewports":[{"id":"phone","profile":"iPhone 15","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"phone"},"unset":[]}
```

Every screen ID must name an existing node (not the root, and not inside another screen); IDs are 1-64 letters, digits, `-` or `_`, unique ignoring case, and no two screen/viewport pairs may make the same `<screen>-<viewport>` name.
The engine refuses anything else, and refuses removing a declared screen's node until the declaration drops it. Save each revision as
checkpoint `<visualID>-r<n>`; `checkpoint.list` and `checkpoint.inspect` return the screens, viewports and defaults it captured.

```sh
flightdeck canvas export-checkpoint CANVAS_ID pairing-r2 --out DIR          # home@phone.html ..., assets/, checkpoint.json
flightdeck canvas export-checkpoint CANVAS_ID pairing-r2 --out DIR --player # the same, plus index.html (= player.html), player.html, player.js, document.json
flightdeck canvas snapshot CANVAS_ID pairing-r2 --out DIR [--screen ID]... [--viewport ID]...
```

Both read one retained checkpoint and never change the canvas. They refuse `version_missing` when the checkpoint's pinned kit is not the one
this build draws (the current kit is never substituted), `checkpoint_missing` for an unknown ID, and `engine_not_ready` while the engine loads.
`--out` must be empty or an earlier export of the same checkpoint (snapshots only add `snapshot@SCREEN-VIEWPORT.png`).

### Clickable flows and the player

Give activatable controls a `navigate` prop (kit.md, Flows) to link screens. `--player` adds an interactive, read-only player to the export:
open `player.html` or its copy `index.html` (the entry the phone viewer opens first; the reply's `entry` is `index.html`) (`#SCREEN_ID` picks the screen, `?size=VIEWPORT_ID` the viewport; an unknown one is the entry screen and the first viewport).
Activating a control with `navigate` changes the screen; inputs work on the page and are never saved. The static pages are still written.
A player export holds at most 64 files (`index.html` counts) and 10 MB (`export_too_large`). On the Mac canvas, the Play button in the header does the same
live: controls respond locally, flows switch screens, and nothing is edited or committed.
