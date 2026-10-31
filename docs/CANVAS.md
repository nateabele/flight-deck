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

`stream` sends stdin bytes in bounded chunks and waits for each reply. Each complete
newline-terminated JSON record (at most 1 MiB) is committed and rendered before the next, and
the output has one result line per record. A partial record at EOF is rejected and never applied.
See "Streaming many small edits" below. Runtime streaming starts when the harness emits
operations, not during model reasoning.

Closing a view retains its engine. Reopening uses the same writer. A WebKit process failure
revokes its lease and replays durable history before accepting more mutations. Recovery
preserves acknowledged authored state, not uncaptured keystrokes. Turning Canvas off revokes
engines immediately; native `read`, `export`, and `status` still work. `read` returns registration
and an opaque replay journal, not a second Swift reduction of the document. Status reports the
latest live engine acknowledgment when one exists. History survives closing the originating tab.

The built-in `apple-kit-1.3.0` supplies semantic SwiftUI-style names with bounded AppKit
aliases: Button/NSButton, text/search/secure fields and editor, checkbox/radio/toggle,
slider/stepper, segments/popup, progress, keyed lists/tables, toolbar/sidebar/window,
sheet/popover, NavigationSplitView, stacks/forms/group boxes/text, scrolling and disclosure, and the
`ManagedHTML` escape hatch. See the bounded
[producer recipes](../Resources/CanvasSkill/references/kit.md). An AppKit alias is a recipe,
not an Objective-C interpreter. Unknown components, props and styles refuse the whole render
plan with diagnostics before any live DOM patch. Strings remain literal text. Executable string
handlers and arbitrary attributes and URLs are unavailable. Markup is only accepted as a
`ManagedHTML` node, which shows it in a script-less, network-less sandboxed frame (see "Managed
HTML" below). Project JavaScript runs in exactly one place: the isolated project adapter's own web
view, which the user selects explicitly (see "The isolated project adapter" below). It never runs in
the shell or the built-in preview.

Use explicit `macOS-15-v2` or `macOS-26-v2` profiles, mini/small/regular/large control sizes,
light/dark/system appearance and a six-digit accent. The default profile remains macOS15;
it never follows an OS update implicitly. Reduced-motion/transparency and active/inactive,
disabled, selected, pressed and focus presentation are supported. The controls use normal
keyboard paths; groups add arrow/Home/End selection and contained sheets/popovers dismiss
locally with Escape. Native materials, titlebar services and Liquid Glass are approximations;
macOS14 has not been measured.

Compatible keyed controls retain dirty values, focus/caret, scroll, selection, and expansion.
Helpers attach once and read current action/binding/serializer metadata after each patch.
Changes to type, input type, binding ID, serializer version or capture privacy reset
incompatible state with diagnostics. Default values preserve dirty edits; explicit `value`,
`checked`, or `valueReset` changes override them. IME defers patches until composition ends. Changed min/max/step/maxLength preserve a dirty
value only if it remains valid; otherwise a reset diagnostic accompanies an authored/default
fallback clamped/snapped to numeric constraints or truncated to maxLength. Explicit
`expanded` changes override local disclosure state; unrelated patches retain it.
Rows, cells, segments and options remain individually authored keyed nodes. No opaque table
array hides their identity. `action` IDs produce local events only; they grant no native or
agent-delivery authority. Private values are omitted by default, and secure values are always
excluded. Checkpoints explicitly capture and restore supported scalar state; see below.

The trusted shell owns the TS engine. Its preview is a stable sandboxed frame loaded only
from bundled fixed code. Native messages/replies carry JSON strings, preserving exact Unicode
object keys. The bridge validates main frame, origin, view identity, lease, versions, size,
and native enablement. Blob transport uses hash-verified base64, bounded at 16 MiB decoded /
24 MiB per bridge frame, avoiding boxed byte arrays. Large-blob main-thread latency remains
a Task11 measurement; this is not a performance claim.

Production assets are reproducibly built by `scripts/build-canvas-production.sh` in both
Debug and Release, with a SHA-256 allowlist and runtime MIT notices. Only
`Resources/Canvas/production` ships. Puppertino CSS is imported only by preview.html; the
trusted shell/history cascade stays separate. `third-party/Puppertino/provenance.json`
pins the unmodified MIT CSS and license bytes. No Apple font or SF Symbol files ship. Task0 gallery, Vue comparison, fixtures, sources,
node_modules, and Node itself do not ship as Canvas runtime assets. The existing
`scripts/build-canvas.sh` continues to build the independent Task0 spike.

Verification commands:

```sh
npm --prefix Resources/Canvas run test:engine
npm --prefix Resources/Canvas run test:browser
npm --prefix Resources/Canvas run bench
FD_TEST_FILTER=CanvasCoordinatorTests,CanvasBridgeTests,CanvasControlTests,CanvasCLITests,CanvasStorageTests ./scripts/test-unit.sh
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh
./scripts/build-ios.sh
./scripts/test-ios.sh
```

Browser regressions run headlessly in installed Chrome; the WebKit harness runs on the
paired dedicated test Mac. It compiles the production native host files and never launches
another Flight Deck app. Its private WebKit termination selector exists only in the test
harness. The kit comparison evidence records geometry and raster coverage separately.
Element comments and explicit native inbox delivery are described below. Streaming, project discovery and managed HTML follow them.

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

## Immutable kit dependencies and exact bytes

`production/kit-manifest.json` is both allowlisted and hash-verified natively. Its seven
pinned byte resources cover CSS, catalog, both OS profiles, renderer implementation,
engine implementation and shipped notices. `kit-lock.json` records the complete manifest;
`kit-releases.json` locks each resource ID/version to its content. The build rejects byte
changes under an existing version even with `--update-kit-lock`. A new version requires an
explicit version bump and `--record-kit-release --update-kit-lock`; existing release entries
must be retained. `ENGINE_VERSION` still identifies the unchanged semantic journal engine;
the separate engine resource pins its exact executable implementation bytes.

TS hooks in `src/kit/resources.ts`:

- `createBundledKitReader(canvasId, lease, transport)` returns exact bytes through the
  main-frame-only `bundledResource` bridge method. The native handler accepts only fixed
  resource names and verifies their production-manifest hashes; it cannot read arbitrary
  filesystem paths. The captured lease and native enablement still apply. CSP can remain
  `connect-src 'none'` and the preview cannot access this method.
- `captureKitResources(manifest, read)` validates versions/dependencies and returns
  `{ manifest, dependencyHash, blobs: [{ pin, bytes }] }`. Use the reader for
  `kit-manifest.json`, decode/parse that JSON, then pass it and the reader to capture.
- `kitDependencyReferences(manifest, profileId)` returns existing `ResourceReference`-shaped
  values for the selected profile plus shared implementation/style/catalog/notices.
- `componentResource(manifest, type)` returns an existing `Resource`-shaped immutable
  component dependency; aliases resolve to the same canonical resource. It depends on the
  pinned catalog blob, so the catalog's bytes must also be retained.

**Hashes are deliberately distinct.** `pin.resource.hash` is an FD-C14N-1 semantic dependency
fingerprint; `pin.blobHash` is SHA-256 of the raw immutable bytes, as native blob storage
requires. Store every returned `bytes` via `host.putBlob`; its returned hash must equal
`pin.blobHash`. Never pass the semantic dependency hash as a native blob address. The
manifest's aggregate dependencyHash is also semantic. TS owns checkpoint metadata,
manifest serialization/blob storage, reuse/restore and missing-version read-only behavior;
no Swift checkpoint or document reducer was added. Missing versions or corrupted resources
are explicit errors, with no fallback to whatever CSS happens to be installed.

## Checkpoints and restore

The TS command protocol supports `checkpoint.create`, `checkpoint.list`, `checkpoint.inspect`,
`scope.inspect`, `restore.preview` and `restore.apply` through the existing opaque
`flightdeck canvas apply` route. See the runnable [checkpoint recipes](../Resources/CanvasSkill/references/checkpoints.md).
No Swift checkpoint/tree reducer or additional native semantic API exists.

Captures freeze an entire selected subtree as shared Merkle node blobs, plus a dependency
manifest and optional supported interaction blob. Document/screen/component/element scopes
use the same stable node identities. Grouping under an immutable containing ancestor checkpoint
never updates that ancestor's manifest. The revision parent, checkpoint grouping parent and
scoped previous/source pointers remain distinct.

A document checkpoint can supply a contained sidebar. Explicit preview compares the expected
authored revision and current scope hash, the full replacement operations, before/after hashes,
affected IDs, dependency resolution and discarded interaction state. Apply rechecks them in the
serialized commit queue and requires the preview's exact request/plan hash. A surviving root
retains its current parent/slot; a deleted root needs an explicit existing parent/anchor. Moved-out
descendants, identity collisions, missing ancestors/resources/cross-node references, foreign
documents, changed shared tokens/providers/actions, inherited profile/accent/provider/action
context and intervening edits refuse before storage writes/publication. Compatible pinned
dependencies are reused without changing outside scopes.

Restore appends one durable event and a new authored revision. Its event retains the typed
original intent separately from the derived plan, source checkpoint, scoped previous entry,
state policy and reset report. Later checkpoints and revisions remain addressable. Original
command fingerprints survive both full journal and snapshot recovery; known retries cross native
permission/lease checks and return the original acknowledgment before stale/preview/CAS checks.
No deliveries or control actions are executed by restore/replay. The mounted History panel
and the semantic commands below add navigation/fork/undo without Swift branch semantics.
Catch-up rendering starts at the preview's actual applied revision and follows committed
transitions with their recorded restore policies. An unseen ack-lost restore applies its policy;
an already-rendered retry does not replay captured values or overwrite newer local typing.
Later ordinary edits retain their own reset behavior, even when reached through an old retry.

The default preserves compatible current dirty controls even when restoring authored values.
Explicit capture requires `capture:"supported"`, an applied DOM revision equal to the checkpoint,
`captureValue:true` and a supported version-1 scalar serializer. Secure/private controls and
opaque browser state are excluded. `restore-captured` affects only those explicit captured
values. Recovery retains their original capture revision, discards incompatible/deleted control
state and never revives it through a later default restore. Uncaptured keystrokes, caret and
browser state do not survive WebKit loss. IME/refused renders cannot be labeled as the latest
authored capture; restore previews also wait for the applied revision to catch up.

Every transitive raw blob address (node, dependency, interaction, manifest and resource) is
passed to native append for export indexing; native code never traverses semantic Merkle edges.
TS verifies raw hashes, semantic hashes, source subtree identity and request coverage on recovery.
Dependency v2 records effective inherited accent and supported semantic node references, including
Label.forId. Restore checks every incoming/outgoing reference against the complete candidate;
outside labels cannot be left pointing at removed descendants. Historical v1 records retain
their original hashes and replay semantics; they are not silently rewritten as new captures.
Missing retained bytes refuse recovery/restore explicitly; available historical bytes with
unavailable implementations stay read-only/exportable until an explicit migration exists.
Ordinary edits retain existing content-addressed bytes without repeating their blob-reference
lists; periodic snapshots retain the complete reference closure. The TS history projection
rebuilds metadata from retained records; its large-history cost remains a Task11 measurement.
No history pruning is enabled.

Task6 renderer2.3.4 / engine `canvas-engine-1+history-1.0.4` remain frozen historical pins.
Current Task7 versions and delivery behavior are recorded below. Task5 renderer2.2.5 / checkpoints1.0.5 remain frozen historical pins. Profile v2
and CSS bytes remain unchanged. All previous ledger entries remain frozen. These are
implementation changes, not fresh native fidelity captures; Task4's evidence keeps its original
version labels.

## Kit reference evidence

Build the standalone shareable gallery with `node Resources/Canvas/build-kit-gallery.mjs`
after building production assets. Run `./scripts/test-canvas-kit.sh --headless` for safe
current-OS offscreen references, or run that script with `--gui` through
`flightdeck run --on m3 --screen` on the dedicated GUI host. Include the generated gallery
with `--include build/canvas-kit/gallery`; fetch the appropriate `evidence-mac15/*` output.
The fixture is outside app Sources and has no native message handler.

Retained measurements, captures, timing and effect gaps are in
[`Resources/Canvas/kit-evidence`](../Resources/Canvas/kit-evidence/README.md). Geometry compares
native alignment rectangles, not raw AppKit frames; opaque backgrounds, local system fonts,
sRGB and explicit 1x/2x pixel dimensions avoid treating translucent bezel alpha as text bounds.
The ±1 logical pixel geometry target is scoped to the recorded controls/conditions, with
Stepper width excluded because the web recipe includes its editable value. Raster captures
and active/focus coverage are recorded independently; there is no universal accuracy score.

Task4 review round 1 adds bounded `NavigationSplitView` (up to three authored panes,
`columnVisibility: all | detailOnly`) and fixes finite derived progress preflight, nested
editing keys, constraint compatibility, nested appearance scopes, slider value/size paint
and disclosure updates. The fixes use kit 1.1.0, renderer 2.1.0, engine implementation
`canvas-engine-1+kit-1.1.0` and v2 profiles; the original v1 release ledger entries are
retained byte-for-byte. v1 descriptors are explicit missing-version/profile errors in the
current path, never silently interpreted with new CSS. Historical descriptors validate from
retained blobs for read/export, while incompatible implementation versions remain read-only.
Fresh geometry and focused slider raster evidence are under `kit-evidence/review-r1`;
the original 1.0.0 raster archive is historical and stale for current CSS. Current-OS
visible raster/focus remains the Task11 gate.


## Scope history UI and CLI

Open a canvas to use the persistent History panel. Scope selection includes retained deleted
nodes. Pick scope highlights the exact stable preview element and reports its rendered revision;
IME/refusal may leave that behind the authored head. Checkpoint labels show containment groups,
while Back/Forward follows the separate scoped logical graph. Edits from historic state become
retained forward choices even without another named checkpoint. At forks, choose a forward
lineage explicitly. Sibling edits do not consume another restored scope’s pending logical edit.
Versioned lineage records retain legacy replay hashes while recording that later scope edit.
The branch picker keeps original tips accessible for selective comparison.

Checkpoint selection, Back/Forward, Undo restore and Compare branch tip prepare read-only
Before/After views. The live DOM remains mounted, including private dirty values and caret.
Leave comparison restores that view without writes. Only Apply comparison commits a subtree
restore. Changing policy, insertion placement, scope or a selected history target invalidates
the reviewed Apply; refresh the comparison and use a separate Apply. Concrete conflicts, dependency versions, incompatible state resets and mixed source
provenance are visible. A stale/expired comparison requires refresh, review and a separate Apply.
A deleted root requires explicit existing parent/anchor selection; implicit ancestor resurrection
is unavailable. Undo can reverse that resurrection without reverting newer siblings.

The [checkpoint/history recipes](../Resources/CanvasSkill/references/checkpoints.md) document
complete CLI JSON for `history.list`, `history.preview`, `history.apply` and `branch.fork` through
`flightdeck canvas apply`. Preview directions are `back`, `forward`, `select`, `undo`, and `branch`.
The latter adopts only the selected scope from an explicit retained branch tip; it does not merge.
Mutation replies report the resulting `branchId`; use it for subsequent ordinary edits. All
semantic calls retain the native apply permission/owner/lease/budget checks. Disabled raw
read/export access stays independent of the semantic engine.

Each restore appends one durable event and forks; the first edit after restore forks again.
Original branch tips and immutable ancestor manifests remain addressable. Merkle before/source
captures, branch provenance and logical pointers are opaque native records. Recovery verifies them
against the journal, snapshots, original-intent index and exact pinned dependencies. Interrupted
appends publish nothing; uncertain acknowledgments reload before planning a retry. Recovery and
navigation invoke no control actions/deliveries. Plan caches are bounded to 64 history and 64
legacy restore comparisons, with no automatic durable history pruning. Large-history projection
and recovery budgets remain Task11 measurements; these tests are correctness evidence.


The synthetic WK targets `--history`, `--restore-ack`, `--composition-race` and `--feedback` can also run
as audited local windowless helpers: compile with `./scripts/test-canvas-webkit.sh --build-only`,
then invoke `build/canvas-webkit/harness` with each target separately. They use prohibited
NSApp activation, assert an unattached WK view at boot and completion (including recovery),
and assert no visible helper window at completion. The default harness path still belongs
on the dedicated test Mac. Fresh Task6 fix evidence used macOS26.5.1; prior m3/macOS15
results remain historical, not fresh claims for the new implementation bytes.


## Element comments and native inbox delivery

The persistent Comments panel supports Comment mode, individual node picking, Add comment,
Reply, Resolve, Reopen and Show anchor. TS `engine/annotations.ts` owns every thread transition,
original subject revision, public authored fallback and orphan rule. A deleted anchor remains
accessible; restoring the same node identity reanchors it. A new lookalike identity never does.
History restore does not remove comments. The selected subject comes from the actual applied
preview, even when IME or a render refusal leaves it behind the authored head. A displayed node
that was already deleted from authored state still has a valid historical anchor.

`history/preview.ts` remains the shared identity/CSS bounds channel. Geometry refreshes do not
change History request controls. `annotations/overlay.ts` maps child viewport CSS pixels through
iframe offsets, border, parent scale/zoom and clipping; child scroll/zoom is already in the DOMRect.
It never multiplies CSS positions by devicePixelRatio. Comment picking suppresses pointer/default
control actions and activation keys. The shell textarea, focus and caret remain mounted while
producer patches move preview controls; a stale iframe activeElement does not reclaim shell focus.

Comments and replies advance journal sequence only. Stable original commands participate in
candidate → durable commit → publish and the snapshot/journal request index. Metadata feedback
avoids unnecessary render replay and does not stale unrelated authored restore comparisons.
Fallback labels use authored public text/accessibility metadata and ancestry, never current private
input values. No automatic screenshot/crop/desktop capture exists. Explicit crop hashes use the
bounded blob API; TS indexes crop/context and all transitive raw references for native export.

Only a trusted shell Send comments or Revise selection activation creates a bounded native intent.
A producer command, local control handler, synthetic DOM click or iframe MessageEvent cannot mint
one. In real WK, even programmatic child postMessage has isTrusted=true; that flag is not gesture
proof. The grant binds canvas, engine lease, stable message ID, action, frozen context hash and
actual destination generation. The shell button click itself is authorization; no second dialog.
The supported destination is the originating tab, with agent/account/project/conversation frozen
natively as its generation. The endpoint address is not part of it: it is looked up at each
attempt. A Claude tab that is offline, or returns at a new address, keeps its queued rows.
Later repinning or an account change cannot redirect queued feedback.

The frozen context names the requested action (`send-comments` or `revise-selection`) and each
thread's root author (`actorId`). The delivered text states the action in plain words and says
that threads from an actor other than `canvas-user` were not written by the user. Records frozen
before these fields existed have neither, and they replay with their original hashes.

The shell disables Send and Revise from the click until the commit settles, so a double click
sends once. Comment mode alone takes a preview pick as a comment anchor; leaving it clears the pick.

`CanvasDelivery.swift` and its small channel protocol own native authority and delivery only.
The append transaction commits the opaque event, descriptor, local authorization and queued receipt
before a drain can run. Permission/lease checks precede dedup, while a known committed duplicate
returns its original acknowledgment even after its ephemeral intent expired or was consumed.
Context is frozen at Send/Revise (256 KiB maximum), rather than reread from newer threads.
Native code checks identity, permission, hash-addressed UTF-8 bytes and limits, not comment/history
semantics. Zod runs without JIT to preserve the production CSP's prohibition on eval.

Codex delegates to CodexPeerInbox.deliver, which injects a ReceiveMessages tool result; an idle
receiver is woken with empty input and a busy receiver reads it at a tool boundary. Claude uses a
narrow native-only PeerMessagingService helper seam. Canvas rechecks permission/destination after asynchronous readiness checks; revocation stops later
injection/wake/follow-up stages. Revocation after possible injection remains uncertain. Canvas never calls the general flush route
with its submitPrompt fallbacks. Missing/unsupported/closed/changed targets retain the Canvas
inbox. The native receiver ID hashes canvas/message/context to avoid lowercase/filter collisions.
Neither channel's current acceptance is a durable receiver/model acknowledgment.

Receipts are outside journal clocks: queued, attempting, delivered (channel accepted), acknowledged,
failed and uncertain. Check delivery status refreshes the panel. The panel asks for status only
on non-terminal rows and renders a row's context JSON when it is opened. The native retry timer
runs only while queued rows exist, backing off from 5 s to 60 s. Durable attempting is written
before any RPC. A crash or acknowledgment loss after possible handoff, including Codex injection
succeeding before wake fails, becomes uncertain and is never blindly retried. A failure before
the send/inject call (helper start, Codex thread status read) is `failed`, not uncertain. Reopening a canvas
can resume only previously authorized local queued rows under current native policy. Disabled
canvases send nothing and revoke new intents/leases. Accepted/attempted history does not resend
on engine/app restart. Export excludes local authorization grants; historical outbox records cannot
manufacture a new user action. There is no archive import or automatic uncertain retry command.

The native schema migration preserves old journal bytes and demotes pre-intent queued outbox rows
to local failed fallback. All stored feedback remains readable/exportable. No automatic pruning
or model/account/live-message test is introduced. The [canonical feedback recipes](../Resources/CanvasSkill/references/feedback.md)
document the implemented semantic commands; managed delivery continues to preserve user edits
and deletions without changing its lifecycle policy.

`./scripts/test-canvas-delivery.sh` runs Foundation-only fake scenarios locally with no app, window,
RPC or account. The `--feedback` WK target additionally drives native mouse events directly into
its own unattached offscreen WK view, checks synthetic click/MessageEvent refusal, durable outbox
and fake acceptance, then kills only that owned WebContent process and verifies recovery without
another delivery. It asserts prohibited activation, nil view.window, isVisible=false and zero
visible helper windows. It never posts global input or opens a Flight Deck bundle.


## Streaming many small edits

`flightdeck canvas stream ID` sends raw stdin bytes to the app in chunks of at most 16 KiB. The
CLI waits for each reply before it reads more, and it does not look inside the bytes. The TS
engine owns framing and every refusal (`src/stream/decode.ts`, `compact.ts`, `producer.ts`).
Native code only bounds the envelope (40 KiB, one 32 KiB base64 chunk), applies the normal
scope, ownership and enablement checks, and lets one envelope run at a time (`engine_not_ready`
otherwise). It has no JSON or record logic. The envelope is `{v, stream, seq, data|end|drain|abort}`.
A repeated `seq` replays its cached reply, a gap is `stream_sequence`, and an idle stream
expires after 60 s. At most four streams are open.

- A record exists once its newline arrives. A partial line or a partial UTF-8 sequence is held
  as bytes, never decoded, never applied. Records are at most 1 MiB. An oversized record is
  rejected once and the decoder resynchronizes at the next newline.
- Each record is its own transaction, committed durably and rendered before the next one runs.
  The reply carries one result per record: `committed`, `rejected` (never reached the engine)
  or `refused`. Valid records around a rejected one still apply. The CLI prints one JSON line
  per record and exits 1 if any was not committed.
- A compact record fills the envelope from the stream context. Its `id` is the event ID. The base
  revision is the revision the stream's last record produced. If another writer moved the head,
  the next record is refused as `stale`, and the stream halts. Later records print `halted`.
  The producer opens a new stream and resends from the first uncommitted ID. Nothing is rebased.
- A retry derives its command from the committed event's original base, so the engine answers
  `duplicate: true` with the original sequence. The same ID with different content is refused.
  Cross-run retries work because the journal holds the original command, not the compact form.
  A `stages` parent ID is bound the same way: its first commit journals a `stream.stages` record holding
  the hash of the whole original record, before any child. The same ID and hash resume (the committed
  children answer as duplicates); the same ID with any other content is refused as `duplicate` before any
  new child commits, including after an engine reopen.
- Backpressure: the app commits at most 8 records per round trip. It refuses a new chunk while
  records are pending (`stream_backpressure`), so there is no queue beyond one chunk. A cut
  stream drops its unfinished record. Committed records stay.
- Three-stage generation: one `stages` record carries a whole screen (a tree of at most 512 nodes).
  The stream expands it into skeleton, content and polish records, each committed and rendered on its
  own, with record IDs derived from the parent ID so a resend is a safe retry. The stages reach the
  same tree as one pass, and every intermediate document renders.

Streaming starts when the harness runs the tool call. The runtime cannot show model tokens
before the harness emits them.

## Project access, discovery and adapters

Swift authorizes and bounds file access (`CanvasProjectAccess.swift`). It never interprets a
byte. The shell reaches it through the main-frame-only `projectList` and `projectRead` bridge
methods. Every call checks that Canvas is enabled and that the originating tab still lives in
the canvas's project. The path must be relative, with no `.`, `..` or empty part. The project root is
resolved once (a configured alias is followed by `realpath`, that one time) and then opened from `/` one
component at a time with `O_NOFOLLOW`, and its device and inode are remembered for this engine's access. A link
substituted for the root or an ancestor after that fails the open, and a different directory at the
same path fails the identity check. Below the root the walk opens one component at a time without
following any symbolic link, so a link inside or outside the project is refused. Only regular files and folders are available. Caps are 1 MiB per file,
512 reads and 16 MiB per engine lease (the total counts the bytes actually read, so a file that
grows while it is read cannot overrun it, and a refused read spends nothing), 1000 entries per folder, 1024 path bytes and 32
components. `.git`, `.env*`, `.ssh`, key and certificate files are hidden and refused. There is
no write path. Listings include a modified time so TS can skip unchanged files.

TypeScript does the rest (`src/project/`). `discoverProject` lists and reads through that
access and never executes project code, runs a package manager or installs dependencies. It
reads package manifests, CSS custom properties, JSON design tokens, React/Vue/Svelte component
files, SwiftUI views, AppKit classes and asset names. It skips dependency and build folders.
Dynamic configuration (a Tailwind config, a theme module) is reported as `not_executed`.
Reads are capped at 200 per discovery and 128 KiB per scanned file. The manifest records
provenance (path, size, SHA-256) for every file read, and its own hash. A second discovery
reuses every file whose size and modified time match, and reads none of them.

The agent keeps `compactManifest` (names and counts) in context and asks for one component
(`project.component`), tokens (`project.tokens`) or a native recipe (`project.recipe`) when it
needs them. Native views map onto the existing HTML kit catalog: a SwiftUI body or an AppKit
member list becomes a tree of kit types with literal labels. A view with no mapping becomes a
labeled group box. This is a scan of declarations, not native execution.

Adapters are chosen explicitly (`project.adapter`) and described by a capability declaration:
`builtin-kit` (default), `project-tokens` (accent color only), `native-recipes` and
`isolated-web`. The two middle ones are labeled approximations, and the label shows in the
canvas status line. A choice records `project.manifest` (the exact manifest bytes) and
`project.adapter` as resources, and `project.register` records selected token, component and
asset files. Versions are content hashes. A checkpoint pins what it was made with, and a changed
file blocks a restore with a dependency conflict, as for any shared resource.

The selection itself is journaled as a `project.adapter.selected` record (adapter, label, manifest
hash and, for the isolated adapter, the build folder and bundle hash). A recovered canvas reads the
latest record, so the status line keeps the approximation label it showed before, and switching back
to the built-in kit is just as durable. Recovery never starts project code: after a restart an isolated
adapter shows "selected earlier, not running" until it is selected again.

## The isolated project adapter

`isolated-web` runs the project's own prebuilt web components. It is selected per canvas and per project,
never automatically:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"project.adapter","adapter":"isolated-web","manifestHash":"HASH","confirm":true,"buildDir":"dist"}'
```

It needs the discovered manifest hash, `confirm: true`, and a `buildDir`: a build output folder of the
canvas's own project that holds `fd-adapter.json`. Nothing is built or installed, and discovery alone never
mounts anything. `fd-adapter.json` (`schemaVersion` 1, `name`, `entry`, up to 32 `fixtures`, `capabilities`) says
what the bundle is and which network responses it may see. TypeScript hashes every file of the folder (at most
150 files and 64 MiB; a symbolic link refuses the selection) and records the bundle with the manifest and the
adapter as resources. Native code receives that list (path, SHA-256, size per file) with the bundle hash, recomputes
the hash itself, and pins the build to it, so the build that runs is the build that was selected (see "Pinned bundle").

### The user decides first

`confirm: true` from an agent only names what the agent wants. Project code runs only after the user allows it in a
native Flight Deck prompt that names the project, the build folder and the pinned bundle hash (Allow or Cancel;
Cancel is the default button).

1. The first selection of a bundle in a canvas answers `adapter_consent_required`: Flight Deck is asking the user.
   Nothing of the project has loaded, not even the entry page. Tell the user to answer the prompt, then select again.
2. After Allow, the next selection mounts. The decision is remembered durably (`adapter-consent.json` inside the
   canvas's own folder, hashes only), for this canvas and this bundle hash, not for a path. A rebuilt or changed
   bundle has a new hash and asks again; the earlier hash stays allowed.
3. After Cancel the selection answers `adapter_consent_denied` and nothing runs. Cancel is not a ban: selecting the
   same bundle again asks again.
4. A prompt nobody answers expires (5 minutes) and leaves the build unrun. A prompt answered after Canvas was disabled,
   the canvas was disposed, the engine lease was revoked or replaced, or the project or originating tab changed is
   discarded: it starts nothing and records nothing.
5. A build of Flight Deck that cannot ask refuses with `adapter_consent_required`. A crash remount never asks: it
   needs the recorded decision for the same pinned hash.

The injected-prompter tests (`CanvasAdapterConsentTests`, the WebKit `--adapter-cases` consent cases) prove this policy.
They are not evidence about the real dialog, which is on the GUI checklist below.

### Pinned bundle

At selection every file is hashed. Native serves only pinned files whose bytes still match; a file that is not in the
pin (new, or a symbolic link) is refused with `adapter_bundle_unpinned` (HTTP 403), and one whose bytes changed or that
disappeared with `adapter_bundle_changed`. Every pinned file is verified before a mount or remount loads anything. A
rebuild of the project folder therefore does not change what runs: select the build again to run the new one, which
also asks the user again because its hash is new.

### GUI checklist: the real consent prompt

Agents cannot click a native alert, so this is the maintainer's check on a real Flight Deck window:

- Select `isolated-web` for a build on a canvas: the alert names the project, the build folder and the bundle hash;
  the canvas keeps showing the built-in kit and the build has not run (no adapter view).
- Cancel: the selection reports `adapter_consent_denied` and nothing runs; selecting again shows the alert again.
- Allow, then select again: the adapter mounts and shows the project's components. Quit and relaunch, select the same
  build: no alert.
- Rebuild the project (different bytes) and select the new build: the alert returns with a different hash.
- Leave the alert unanswered while disabling Canvas or closing the canvas, then answer Allow: nothing mounts and the
  next selection asks again.
- Return is Cancel (Cancel is the default button).

What native code builds (`CanvasProjectAdapter.swift`):

- A SEPARATE `WKWebView` with its own non-persistent website data store, its own web process and an empty
  user content controller: no script message handler, no user script, no bridge, no local-control token, no
  control socket. `window.webkit` does not exist in it. A non-persistent store keeps website data off disk and apart
  from the shell's; it does not prove that every transient storage API (in-memory cookies, local storage for the page's
  lifetime, caches) is disabled, and none of them is blocked on purpose. Its view is placed over the shell's preview
  area; the shell only reports where that area is.
- It loads only from `fdproject://app/`. The scheme handler reads the pinned files of the build folder through
  `CanvasProjectAccess` (same no-follow walk, secret-name refusal, size and count caps, read-only; 8 MiB per
  file, 4096 reads and 128 MiB per mount). Only GET and HEAD are served. A path outside the pin is refused (403).
- Network is denied three ways: every response carries a content security policy (`default-src 'none'`,
  `connect-src 'self' fdproject:`, no frames, objects or forms), a content rule list blocks http(s),
  websockets and ftp, and the navigation delegate cancels everything outside the scheme (file:, http(s):,
  about:, data:, popups). The only "network" is a fixture response the manifest declares: a URL path mapped to
  a file of the build folder, with a status and content type.
- Native never interprets the page's replies. The shell sends a schema-checked envelope
  `{channel, nonce, instance, id, kind, payload}` of at most 4 MiB, bound to the canvas and engine lease (every
  bridge call is) and to the native-issued instance ID and nonce. It carries mount, apply, capture, restore,
  dispose, plus resolve, pick, highlight and pick-mode for element mapping and geometry. The shell validates every
  reply with a strict schema, the same instance, nonce and request number, and bounded geometry. A reply naming
  another instance, a native-effect kind or an extra field is refused.
- Element mapping: rendered elements carry `data-fd-node`. Resolve, pick and highlight run in an isolated content
  world, so page-world prototypes cannot change them. While picking, the user's click in the adapter view is held
  for the shell and never reaches the page. Comments and history use the same selection path as the built-in preview.
- Recovery: when the adapter's web process ends, native code mounts a NEW instance of the same pinned build
  (needing the recorded consent for that hash, never asking again). The shell then re-mounts the committed revision
  by itself (a one-second watch while it is idle), restores the region and the pick mode, and shows "adapter
  recovering", "adapter recovered" or "adapter failed" as it is. The engine, the journal and its lease are never
  involved, and a report or request from the old instance is ignored. Recovery counts as done only when the new instance
  acknowledges the committed revision (the same check as an ordinary apply); a mismatch is reported as failed, publishes
  nothing, and leaves the instance marked incomplete so the next one-second pass retries it.
- Races and time: every mount carries a generation. Each await re-checks it, a pending view is torn down when it is
  superseded, disposed or loses its lease, and a stale mount can neither replace a newer instance nor publish after
  disposal. A recovery remount is queued with the generation current when the process was lost, and refuses
  before any side effect if it was disposed or another selection was made since, so a queued remount cannot reload the
  project after `dispose`. A request that the page never answers times out on its own timer, so the timeout does not depend on
  WebKit settling its promise, and dispose is bounded (1.5 s) even if the page hangs.
- Presentations: `restore-captured` really calls the adapter's `restore`, and the shell acknowledges only the nodes
  the adapter reports as restored; a node it did not restore is reset and said so, and an adapter without
  `stateCapture` resets with "adapter does not restore captured state". Every render the adapter acknowledges updates
  the shell's rendered revision, so Send comments without a selection freezes the revision that is on screen.

The project contract is one function, `window.flightdeckAdapter.handle(requestJSON)`, returning a promise of the
reply JSON (see `Resources/Canvas/test/fixtures/adapter-project/bundle/adapter.js`). The adapter renders the document's
nodes with the project's components, so node types may be the project's own component names. Those documents do not
render in the built-in kit. A checkpoint of such a document needs each custom type registered with
`project.register` (resource `project.component:TYPE`), and refuses with a clear message otherwise.

Limits. This is isolation by a separate process, data store and scheme, not a claim that arbitrary code is harmless:
project code runs, with CPU and memory of a web process, inside the build you named. Inline scripts are blocked by the
policy, so the build must use script files. There is no history comparison view and no restore preview of discarded
state for this adapter. Capture and restore work only if the manifest declares `stateCapture`, and the engine still
decides which controls may be captured. The adapter view's placement over the shell was checked in a windowless
offscreen view; it has not been looked at in a visible window. There is no per-control history. A project whose
build needs a dev server, a service worker, cookies or storage is out of scope: the website data store is
non-persistent, and the transient APIs are not otherwise disabled. The
bundled WebKit tests ran on macOS 15.7.2 only. The earlier named-content-world probe was not adopted, because the DOM is shared.

## Managed HTML

A `ManagedHTML` node (`html` up to 256 KiB, `mode` fragment or document) shows markup in a
frame with `sandbox=""` (no allow-scripts, no same-origin, no forms) and a content security
policy placed before the markup (`default-src 'none'`, `script-src 'none'`). Scripts, inline
handlers and `javascript:` links do not run and no network is reachable. A changed `html` prop
reloads the frame, and the render reports `managed HTML reloaded`; other props keep it. The shell's
navigation delegate cancels every navigation but the bundled shell and preview, and the preview's
own `about:srcdoc` frame; real WebKit cancelled the managed frame until that was allowed. Script
state is never preserved. The analysis (`analyzeHtml`) counts scripts, handlers, script URLs and
embeds for labels and refusals. It is not what contains the markup: the sandbox is. The node is
one commentable element. Scripts run only in the isolated project adapter's own web view, never in this frame.

## Measured costs (Task 9)

`npm --prefix Resources/Canvas run bench` runs `bench/benchmark.ts` on the three registered
workloads and ten repeated edits. It compares what a producer must emit, with equal final
output, for an efficient legacy Edit-tool patch and for the canvas. A full legacy rewrite is
shown only as a reference. The legacy file is a modeled one-element-per-line HTML emitter over
the same document. Token figures are estimates from the emitted text, not model usage. There is
no model, no rendering and no WebKit in the loop. `bench/results.json` holds every case.

| Workload (10 repeated edits) | Legacy patch, bytes | Canvas compact, one call per edit | Canvas compact, all in one call | Canvas verbose command | Legacy full rewrite (reference only) |
|---|---|---|---|---|---|
| desktop-settings | 2,304 | 1,590 (−31%) | 933 (−59.5%) | 3,524 (+53%) | 21,781 |
| project-web-dashboard | 2,127 | 1,572 (−26.1%) | 915 (−57%) | 3,506 (+64.8%) | 16,598 |
| mobile-settings | 2,280 | 1,536 (−32.6%) | 879 (−61.4%) | 3,401 (+49.2%) | 12,929 |

Estimated emitted tokens, same cases, as the reduction against the legacy patch (negative is a saving). The
first figure counts words, digit runs and punctuation; the second is bytes ÷ 4.

| Workload | Compact, one call per edit | Compact, all in one call |
|---|---|---|
| desktop-settings | −17.2% / −31.0% | −40.1% / −59.7% |
| project-web-dashboard | −12.6% / −25.8% | −36.8% / −57.1% |
| mobile-settings | −23.4% / −32.6% | −45.6% / −61.7% |

- Cases where one compact edit costs more than the legacy patch (one call per edit): desktop-settings change one table cell, insert row; project-web-dashboard replace title, change one table cell, insert row; mobile-settings none.
  Single-cell and label edits are cheap for a patch, and the canvas call has a fixed wrapper (`flightdeck canvas stream ID <<'EOF'`).
- The verbose engine command costs 49 to 65% more than the legacy patch. Compact records exist because of that.
- Creation, in bytes (legacy HTML only, with no CSS, which favors legacy; canvas compact one pass; one `stages` record; hand-written stages): desktop-settings 2,139 / 2,740 / 2,739 / 4,793; project-web-dashboard 1,638 / 2,238 / 2,237 / 4,242; mobile-settings 1,246 / 1,548 / 1,547 / 2,845.
  A `stages` record costs the same as one pass and still commits as skeleton, content and polish.
- First use: the canvas skill (SKILL.md, commands.md, kit.md) is 14,775 bytes against 13,383 for the legacy guide, so it costs more to read once.
  The compact project manifest is 369 bytes and a color-token query 475; later edits add nothing. Cold discovery of the fixture project read
  10 files (131,023 bytes); warm discovery read 0 and reused 10.
- In-process validate-and-commit through an in-memory host: p50 4 to 5 ms and p95 18 to 24 ms over 11 records. That excludes native storage, rendering and any frame.

These are measurements, not a pass. The 40% target at equal quality is not met by one call per
edit. It is met only when all ten edits share one call: by the bytes ÷ 4 estimate on all three
workloads, and by the word-count estimate on two of the three (not project-web-dashboard). The quality check is that
both paths end at the same document (and the legacy patches reproduce its HTML). It does not
compare rendered appearance or a live model.


Current Task9 assets: `apple-kit-1.3.0` (the catalog gained `ManagedHTML`, and the kit CSS its frame rule),
`canvas-renderer-2.5.3` and `canvas-engine-1+project-1.3.0` (stream sessions and intent binding, project
queries, the isolated adapter's shell side with pinned-bundle mounting, automatic recovery and bounded timeouts, and the
engine's `head`, `committedEvent` and `diagnostics` getters). `macOS-15-v2` and `macOS-26-v2` are unchanged. Eleven ledger
entries were appended in all (74) and every earlier entry is untouched, so a checkpoint that pinned `apple-kit-1.2.0`,
renderer 2.4.x or engine `feedback-1.0.x` still finds its exact bytes. These checks are not new native kit fidelity
captures or Task11 latency measurements.

Serialize app/Xcode builds with Node and Playwright checks: the native Canvas asset phase runs
npm ci and replaces node_modules. Compile the standalone windowless WK harness after assets
are final, then run each targeted process separately. Native unit class names include
CanvasCoordinatorTests, CanvasBridgeTests, CanvasControlTests, CanvasCLITests, CanvasStorageTests,
CanvasDeliveryTests, CanvasDeliveryCodexTests, CanvasSkillTests, CanvasSkillLifecycleTests,
CanvasProjectAccessTests, CanvasProjectAdapterTests and CanvasAdapterConsentTests.
New XCTest declarations keep @MainActor on its own line so the source-based runner discovers them.

## Flight Control v2 comps (Task 10)

Planning v2's comps are canvases an **intake** owns, not a tab. The interfaces below were agreed with the Planning v2 session against its
approved spec (§7 and §8 of `2026-10-31-flight-control-planning-v2-design.md`). Nothing here changes what a tab's canvas does, and the
whole path is **off by default**: the rollout switch `FlightDeckCanvasCompsProvider` (`CanvasPreferences.compsProviderKey`) is separate from
Settings → Devices → Canvas, and while it is off `CanvasProvider` answers `.legacy(.rolloutOff)` without creating anything. No VisualBlockView,
ThreadRunner, `thread.message` or `ProviderHost` exists in this branch (checked with Qartez over `IntakeKit` and `Sources/FlightDeck/Intake`);
`CanvasAttachmentView` is the standalone component that `VisualBlockView` embeds, and `IntakeService` is used for one thing only, the intake's project.

**Create.** `flightdeck canvas create --intake UUID --visual ID` returns `{canvasId, documentId, owner:{kind:"intake", intakeId, visualId, projectId},
state, engine}`. One (intake, visual) is one canvas, also after an app restart; each revision of the visual is a checkpoint `<visualID>-r<n>` in it.
Closing a tab never touches an intake's canvas or any canvas's history. The registration's `owner` is additive (`canvases.json` records from before
load with none), and an intake canvas is bound to the intake's UUID where a tab canvas is bound to the tab's.

**Who may use it.** `ControlCaller.intakeRunner(UUID)` is the detached runner of one intake, proven by a token the app makes for it
(stateless: `intake-runner:<UUID>.<hex HMAC-SHA256 of that prefix and UUID under the persisted control secret>`, `ControlEnvironment.intakeRunnerToken` and `intakeRunner(forToken:)`, nothing held in memory, so a runner that outlives the app still verifies after a restart; a tab token never verifies as a runner and a runner token never as a tab). An intake canvas accepts that intake's runner and callers inside the
app (`CanvasControl.appRequest`, which crosses no socket) and refuses every other caller with `out_of_scope`: a tab's token, another intake's runner, a bare
shell, an invalid token, at every scope level. A tab's canvas refuses runners. Under the read-only scope a runner's writes are refused like any agent's.
**Minting the token into a runner's `FLIGHT_DECK_CALLER` is Planning v2's P1 and is not in this branch.** The verifier is: tests mint with the same functions and show a token verifies through a service rebuilt from the same defaults domain, is refused for another intake, another secret or as a tab, and reaches only its intake's canvas.

**Screens and viewports.** Declared in the root's props (`screens`, `viewports`, `defaultScreen`, `defaultViewport`; see the skill's `commands.md`). The engine
refuses a screen ID that names no node, an unsafe or duplicate ID, a nested screen, the root as a screen, a viewport outside 100-4096 x 100-8192 or past 32 screens and
16 viewports. The declaration is document metadata, not a kit prop, so the catalog and kit version are unchanged. A checkpoint of the root freezes it;
`checkpoint.inspect` and each entry of `checkpoint.list` return `screens`, `viewports`, `defaultScreen` and `defaultViewport` as captured.

**Export one checkpoint.** `canvas export-checkpoint CANVAS CHECKPOINT --out DIR` writes one script-less page per screen x viewport named `<screen>@<viewport>.html`,
`assets/` (the pinned `kit.css`, kit catalog, both profile JSONs and `NOTICES.txt`, plus any resource blobs, all linked by relative path) and `checkpoint.json` (the frozen
document, kit manifest, hashes of every file, versions, licenses, `pages` and `entry`). The reply is `{entry, files, checkpointId, treeHash}`. TypeScript builds the markup
from the same render plan the live renderer applies (`src/renderer/static.ts`; a browser test compares the two DOM trees for the whole kit gallery); Swift writes the files.
The pages' policy is `default-src 'none'; script-src 'none'`. Fonts: the kit uses the system font stack and ships no font files, so there is none to export. A checkpoint with no
declaration exports one implicit page `root@default`. `version_missing` is returned when the checkpoint pinned no kit, pinned a kit version this build does not draw,
or a pinned byte is missing or differs; the current kit is never substituted. Nothing reads the live document, so later edits cannot change an export, and an export never moves a
branch head. Confinement: `--out` must be absolute (the CLI resolves a relative one against the caller's folder), is created if absent, must be empty or an earlier export of the same
checkpoint, is never followed through a symlink, and only the plan's names (validated, at most 3 path parts) are written, the manifest last. Bounds: 256 pages, 8 MiB of HTML,
32 MiB of assets (`export_too_large`).

**Snapshots.** `canvas snapshot CANVAS CHECKPOINT --out DIR [--screen ID]... [--viewport ID]...` and `CanvasSnapshotter.render(artifact:screens:viewports:to:)` write
`snapshot@<screen>-<viewport>.png`. Default set: every screen at the default viewport plus the default screen at every other viewport; `--screen` alone means those screens at the
default viewport, `--viewport` alone the default screen at those, both their product. The offscreen view loads the export folder (the pages the phone and a release load),
never the live engine view, so capturing cannot disturb a canvas someone is editing or move a head. **Layout is proved final by measurement, not by a frame:** an offscreen WKWebView
runs no `requestAnimationFrame` (measured on macOS 15.7.2: 0 callbacks in 0.8 s), so before each capture `CanvasLayoutProof` needs three consecutive identical samples, at least 50 ms apart,
of `document.fonts.status == "loaded"`, `readyState == "complete"`, every linked stylesheet applied, and a hash of every node's box plus the scroll size; after the capture the layout is measured
again and must equal the proven one, or the capture repeats (up to 3). A page whose stylesheet never loads is refused `layout_not_final` after 8 s and no PNG is written.

**Attachment.** `struct CanvasArtifact: Codable` is the durable `canvas.ref.json` model (`canvasID, documentID, branchID, checkpointID, screens, viewports, createdBy, intakeID, visualID, revision`),
never a URL. `CanvasAttachmentView(artifact:mode:screen:viewport:nextCheckpointID:onSave:)` takes the app's canvas from the environment (`\.canvasAttachmentEngine`) and says Canvas is unavailable without it.
`.readOnly` mounts the exact checkpoint's export folder (`loadFileURL` scoped to it, JavaScript off) and its model sends queries only. `.edit` accepts text operations only (`text`, or `setProps` of
`text`, `title` or `label` with string values, in the document scope) and local screen/viewport switching; it starts from the artifact's checkpoint (restoring to it on a new branch if the document moved on),
previews with `render.static`, and `save()` creates `nextCheckpointID` once (a retry reuses it) then calls `onSave`. `.annotate` adds annotations on the checkpoint's own revision. The limits are enforced
where commands are sent (`CanvasAttachmentPolicy`), not by hiding controls. The AppKit/SwiftUI layer has no UI test; that gate is pending for Task 11.

**Comments to the intake's thread.** An intake canvas's outbox destination is `{kind:"intakeThread", intakeId, threadId}` (optional `destination` on the descriptor; the app names the thread, the page cannot).
`protocol IntakeThreadInbox { func deliver(_ m: IntakeThreadMessage) throws }` is the hook; `IntakeThreadMessage` is `{intakeID, threadID, text, source:"canvas", action, canvasID, checkpointID, elementID, subjectRevision, messageID}`.
The canvas never writes `commands.jsonl`. With no inbox installed (the state of this branch) the click is refused `threads_unavailable` and nothing is queued. The drain records the receipt only after `deliver` returns;
a throw leaves the row queued and retries the same `messageID` (five generic failures end as `uncertain`; `IntakeThreadInboxError.rejected` ends as `failed`); a crash or lost acknowledgment redelivers it. That is
exactly-once only because the receiver drops a repeated `messageID`; the tests use a fixture receiver for that and cannot show P1's does. The frozen feedback context also names `checkpointId` when a checkpoint exists at the subject revision.

**Legacy HTML import.** `{"kind":"html.import","importId":"...","html":"...","title":"..."}` makes a new branch `legacy-<importId>` labeled "Imported legacy HTML: ..." holding one `ManagedHTML` node. It has no source
checkpoint and no restore or history event, so it claims no ancestry; both steps use event IDs derived from `importId`, so a retry or a restart between them finishes the same import.

**Provider and fallback.** `CanvasProvider.canvas(intake:visual:)` returns `.canvas` or `.legacy(reason)` (`rollout_off`, `canvas_disabled`, `app_absent`, `engine_not_ready`, `version_missing`, `refused`) and never
fails the round. With the app socket absent the CLI exits 69 and says `open Flight Deck to make comps`.

Versions: `apple-kit-1.3.0` and the profiles are unchanged; `canvas-renderer-2.5.5` and `canvas-engine-1+project-1.5.0` (the validation in the shared model changed the renderer bytes; the engine gained static pages,
export, legacy import and the feedback checkpoint ID). Two ledger entries were appended and no earlier one changed.

### Task 10 fix round

- **Runner tokens are stateless** (above). **Save is the displayed edit:** `checkpoint.create` takes an optional `expectedBranchId`; the attachment pins it and `expectedRevision` to the last acknowledged edit and derives the event ID from that identity. The engine refuses a moved head (`stale`), another branch (`branch`) and an existing ID made by anything else (`identity`), and answers a repeat of the same save with the original. Swift only checks that the retained entry has the displayed revision and branch.
- **Export identity:** `checkpoint.json` also carries `canvasId`; a non-empty `--out` is replaced only by an export whose canvas, document, checkpoint and tree all match, and Swift checks the manifest against the envelope and the canvas it asked. It reads no document semantics.
- **Historical renderer and profile:** the pages are drawn by this build's render plan, catalog and profile metrics, so export now refuses `version_missing` unless the checkpoint pinned exactly this renderer version and the byte-identical kit catalog and profile JSONs this build would write. There is no list of "equivalent" versions: after any renderer bump older checkpoints refuse until a migration exists (Task 11).
- **Picker follows the mode:** `CanvasAttachmentPicker.configure` installs and removes the isolated script and handler on every update, page JavaScript follows the mode through `decidePolicyFor`, and the page reloads when that changed (WebKit-checked on one mounted view). The navigation delegates are spelled for both SDK generations (`#if compiler(>=6.2)`): on the Xcode 26 SDKs the old spelling only "nearly matches" and is never called.
- **Working previews** are new files in the attachment's own folder beside a copy of the pinned stylesheet; the immutable export folder gains nothing.
- **Names:** the engine refuses a declaration whose screen IDs, or viewport IDs, differ only by case, or whose pairs would write one snapshot name (`a`+`b-c` and `a-b`+`c`). Path parts may be 200 bytes so 64-byte IDs work (134-byte page, 142-byte snapshot). Swift refuses duplicate names ignoring case before writing, and a snapshot selection that would collide before rendering.
- **Provider:** only a `ready` engine is a canvas. `failed` falls back (`engine_failed`), `loading` and `replaying` are polled (bounded) and fall back as `engine_not_ready`, `disabled` and unknown states fall back. A real `CanvasControl` whose runtime cannot be made or booted is tested.

### Task 10 fix round 2

- **A runner is refused everywhere but its canvas, at the shared boundary.** `ControlScope.permits` answers a `.intakeRunner` before any scope shortcut: every `FleetCommand` (presence included) is refused at every scope level, and a request goes to `runnerPermits`, an exhaustive switch with no `default` that allows only the canvas requests (reads at any scope, writes unless the scope is read-only). The app still checks a canvas request is of the runner's own intake. The wire answer is `out_of_scope` for all of it, peer and delegation included.
- **A reused export is trusted against a sealed record, not its own manifest.** When an export finishes, native code writes a completion record beside the folder (not in it) naming the canvas, the REGISTERED document, the checkpoint and tree, the manifest's entry and page mapping, and the SHA-256 of every file written, `checkpoint.json` (the source) included, under an HMAC with a random key kept in the exports root. `verified` accepts a folder only if the MAC holds, the identity matches the expected canvas, registered document and checkpoint, every file still hashes to the record, and the manifest agrees with the record field for field, including its own hash map. A plan is itself refused unless its manifest's hash map covers exactly its pages and assets by the hash of the bytes it will write. A folder that exists but does not verify is refused (`export_cache_invalid`), never served and never replaced; a verified one is reused without asking the engine, so a checkpoint this build can no longer draw stays usable from its cache without any old code running. Limit: the record and the folder share one user account, so this defends against a changed or stale folder, not against a process that can read the key.
- **Mount compares identity:** an artifact whose canvas, document or branch differs from the retained export's is refused `checkpoint_missing`.
