# Flight Deck Canvas

Canvas is an app-owned preview engine, off by default. Enable it in Settings → Devices →
Canvas. Explicit native enablement delivers the managed `flightdeck-canvas` skill for
normal agent discovery; Flight Control previews remain independent.

Inside a Flight Deck tab:

```sh
flightdeck canvas create
flightdeck canvas status CANVAS_ID
flightdeck canvas open CANVAS_ID
flightdeck canvas read CANVAS_ID
flightdeck canvas apply CANVAS_ID '{"eventId":"edit-1","actorId":"producer","scopeId":"root","branchId":"main","baseRevision":"REVISION_FROM_STATUS","transactionId":"tx-1","operations":[{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"title","type":"text","props":{"text":"Hello $&"},"children":[]}}]}'
flightdeck canvas stream CANVAS_ID < commands.ndjson
flightdeck canvas export CANVAS_ID > canvas-export.json
```

Outside a tab, `create --session ID` selects the originating live tab. A tab cannot claim
another origin. Existing local-control scope applies; own-session callers cannot read or
write another tab's canvas. Canvas requests are local-only, even from a paired phone.

`create` starts the bundled engine offscreen. Poll `status` until `state` is `ready`, then
use `engine.revision` as the command's base revision. The initial root ID is `root`, and the
initial branch is `main`. Engine instance/generation leases are issued by the app and are
never producer arguments. Commands received during loading/replay or another command return
`engine_not_ready`, with no hidden mutation queue. Retry the same event ID after recovery;
reusing it with different content is refused. Acknowledgments include committed sequence,
revision, and renderer diagnostics. Rendering follows commit; a renderer refusal retains
the previous preview and does not undo an already-durable command.

`stream` reads complete newline-terminated JSON commands, at most 1 MiB each, and waits for
each acknowledgment before consuming another command. EOF with an incomplete line is an
error. Runtime streaming starts when the harness emits operations, not during model reasoning.

Closing a view retains its engine. Reopening uses the same writer. A WebKit process failure
revokes its lease and replays durable history before accepting more mutations. Recovery
preserves acknowledged authored state, not uncaptured keystrokes. Turning Canvas off revokes
engines immediately; native `read`, `export`, and `status` still work. `read` returns registration
and an opaque replay journal, not a second Swift reduction of the document. Status reports the
latest live engine acknowledgment when one exists. History survives closing the originating tab.

The fixed declarative renderer currently supports `document`, stacks, text, Button,
TextField/SearchField/SecureField/TextEditor, Toggle/Checkbox, Picker/Option,
DisclosureGroup/Summary, ScrollView, Divider, ProgressView, and Spacer. This is the M1 base,
not Task4's calibrated Apple-style kit. Unknown components visibly refuse rendering. No raw
HTML, executable string handlers, project scripts, file access, or arbitrary navigation is
accepted. Compatible keyed controls retain dirty values, focus/caret, scroll, selection, and
expansion. Changes to type, input type, binding ID or serializer version reset incompatible
state with diagnostics. Default values preserve dirty edits; explicit `value`, `checked`, or
`valueReset` changes override them. IME defers patches until composition ends.

The trusted shell owns the TS engine. Its preview is a stable sandboxed frame loaded only
from bundled fixed code. Native messages/replies carry JSON strings, preserving exact Unicode
object keys. The bridge validates main frame, origin, view identity, lease, versions, size,
and native enablement. Blob transport uses hash-verified base64, bounded at 16 MiB decoded /
24 MiB per bridge frame, avoiding boxed byte arrays. Large-blob main-thread latency remains
a Task11 measurement; this is not a performance claim.

Production assets are reproducibly built by `scripts/build-canvas-production.sh` in both
Debug and Release, with a SHA-256 allowlist and runtime MIT notices. Only
`Resources/Canvas/production` ships. Task0 gallery, Vue comparison, fixtures, sources,
node_modules, and Node itself do not ship as Canvas runtime assets. The existing
`scripts/build-canvas.sh` continues to build the independent Task0 spike.

Verification commands:

```sh
npm --prefix Resources/Canvas run test:engine
npm --prefix Resources/Canvas run test:browser
FD_TEST_FILTER=CanvasCoordinatorTests,CanvasBridgeTests,CanvasControlTests,CanvasCLITests,CanvasStorageTests ./scripts/test-unit.sh
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh
./scripts/build-ios.sh
./scripts/test-ios.sh
```

Browser regressions run headlessly in installed Chrome; the WebKit harness runs on the
paired dedicated test Mac. It compiles the production native host files and never launches
another Flight Deck app. Its private WebKit termination selector exists only in the test
harness. Full control fidelity, checkpoints/history, delivery, and project adapters remain
their approved later tasks.

The canonical skill is `Resources/CanvasSkill`, packaged separately from the unconditional
`ClaudePlugin/skills` source. Release delivers it to the stable writable
`claude-plugin-release/skills/flightdeck-canvas` and each configured/launched Codex account's
`CODEX_HOME/skills/flightdeck-canvas`. It never replaces developer instructions or account
configuration. Debug/reset launches do not deliver into live homes; filesystem tests explicitly
permit only temporary destinations. Both SKILL.md and bounded reference files are managed.

A separate `.flightdeck-canvas-managed.json` in the destination skills root tracks ownership
per file. Updates replace only unchanged managed bytes. User edits, deleted files, and a deleted
whole skill directory survive updates and disable/re-enable. Disable removes unchanged managed
files while retaining their application-removal state, so re-enable can restore those files.
Unowned files and other skills are untouched. Cleanup never recursively deletes directories.
A damaged manifest or symlink fails closed and is reported in Settings.

Delivery runs on a serial utility queue with generation checks and atomic writes; account launch
waits at most two seconds. The native preference and lease revocation take effect immediately,
even if disk cleanup remains pending. A stalled disk cannot be forcibly cancelled: pending/failed
cleanup is shown in Settings, and a late operation cannot supersede the queued current decision.
Toggle Canvas or reopen a tab to retry a failed copy. Retained status/read/export access is unchanged.

After delivery/removal, existing Claude tabs use the normal active/idle `/reload-plugins`
scheduler, including adopted tabs at startup. Current Codex (>=0.163) terminal clients share
their account daemon with the native client; bounded `skills/list` with `forceReload: true` and
actual live working directories refreshes that existing connection. Restore refresh runs after
`verifyHandshake`, without creating another daemon or a turn. An isolated 0.164 fake-upstream
probe established that the same loaded thread's next skill block reflects additions/removals;
this is not a direct TUI end-to-end test. History can retain prior skill text, so native disable
checks remain authoritative. Older independent stdio/TUI paths may need a new tab or a convenient
terminal restart if discovery is missing; Flight Deck never kills sessions to refresh skills.
