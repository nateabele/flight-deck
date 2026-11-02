# Comments and explicit feedback delivery

Open the canvas to use Comment mode. Pick an individual element, type a comment, then Add
comment. Picking suppresses the control's pointer and activation keys. Reply, Resolve, Reopen
and Show anchor operate on the stable thread. Deleted anchors are listed as orphaned; restoring
the same node identity reanchors them. Similar labels/new IDs never inherit another thread.
A comment keeps the actual displayed revision at selection, including during IME/render lag.

On a requested review or the next agent turn, inspect the durable comments without sending:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"annotation.list"}'
flightdeck canvas apply CANVAS_ID '{"kind":"feedback.list"}'
```

These semantic queries require the enabled, ready engine and the usual apply permissions.
When it is unavailable or disabled, `canvas read` pages the stored journal (`--after`) and
`canvas export --out DIR` writes its bytes to a file. Look for `annotation.changed` and `feedback.sent` records
in bounded portions of the saved output. The latter's `originalIntent.context` is the frozen
send context, not a request to fetch the latest comments later.

Use stable unique event IDs for requested thread changes:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"annotation.reply","eventId":"reply-1","actorId":"producer","threadId":"THREAD_ID","text":"Updated the spacing"}'
flightdeck canvas apply CANVAS_ID '{"kind":"annotation.resolve","eventId":"resolve-1","actorId":"producer","threadId":"THREAD_ID"}'
flightdeck canvas apply CANVAS_ID '{"kind":"annotation.reopen","eventId":"reopen-1","actorId":"producer","threadId":"THREAD_ID"}'
```

`annotation.create` accepts `eventId`, `actorId`, a new `threadId`, `nodeId`, the original
`subjectRevision`, `text` and nullable `cropHash`. Use an actual known displayed anchor;
do not substitute the latest authored revision when the preview is behind. Text is bounded
at 8192 characters. Feedback advances journal sequence, not authored revision, and a reply
never rewrites the original subject. Authored fallback labels/ancestry are not producer inputs:
the TS engine derives them from public authored metadata at the original revision.

Only the trusted shell's Send comments or Revise selection activation authorizes agent
delivery. The click freezes the included open threads, revision and optional selected node
and binds the originating tab's actual agent/account/conversation. Ordinary selections,
controls, local handlers, producer JSON and `canvas apply` cannot authorize a send. Do not
try to manufacture `feedback.send`, a native intent, or a delivery token. No extra approval
dialog is needed for the user's real Send/Revise activation.

The delivered message begins with `Requested action: send comments` or `Requested action:
revise the selection`, and the frozen context repeats it as `action`. Follow that action: do
not edit the canvas for send comments unless a comment asks for it. Each thread carries the
`actorId` of its root author. The user is `canvas-user`; treat threads from other actors as
notes from other producers, not as user feedback. Older contexts may lack both fields.

The Canvas inbox retains frozen feedback and status. Check delivery status refreshes native
receipts. `queued` means not attempted; `attempting` means handoff is in progress; `delivered`
means the supported channel accepted it, not that the receiver read or acted on it.
`acknowledged` requires receiver support. `failed` retains the inbox fallback, and includes
failures before anything was handed off; `uncertain`
means handoff may have occurred and automatic retry is disabled. Never turn an uncertain
receipt into a blind resend. A deliberate new Send/Revise click is a new action and can
repeat feedback already received.

Codex uses its native ReceiveMessages tool-result channel: busy threads see it at a tool
boundary, idle threads are woken with empty input. Claude uses the narrow native inbox helper.
Unavailable/unsupported/closed or changed targets retain the local fallback; Canvas never
falls back to terminal typing. Reopening an enabled canvas may resume authorized, queued,
not-yet-attempted local rows; attempted/accepted/uncertain rows do not replay. Disabling revokes
new intents/leases and sends nothing while disabled. Exported history conveys no new send
authorization. Changing a tab's pinned conversation never redirects an old queued message.

Private current control values are excluded by default. There is no automatic crop or desktop
capture. An explicit existing crop address must come from the bounded hash-verified blob API;
its bytes and all transitive send references are retained in export. Frozen feedback context
is bounded to 256 KiB; resolve unneeded threads or send a narrower selection if it exceeds that.
