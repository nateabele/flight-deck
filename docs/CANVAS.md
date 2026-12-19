# Flight Deck Canvas

Canvas is an app-owned preview engine, always on: there is no setting for it. The app delivers the
managed `flightdeck-canvas` skill for normal agent discovery; Flight Control previews remain
independent. The only run with Canvas off is a `-FlightDeckResetState` run (tests), where every
operation but `read`, `export` and `status` answers `canvas_disabled`.

Inside a Flight Deck tab:

```sh
flightdeck canvas create
flightdeck canvas status CANVAS_ID
flightdeck canvas open CANVAS_ID
flightdeck canvas read CANVAS_ID [--after SEQ] [--limit N]
flightdeck canvas apply CANVAS_ID '{"eventId":"edit-1","actorId":"producer","scopeId":"root","branchId":"main","baseRevision":"REVISION_FROM_STATUS","transactionId":"tx-1","operations":[{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"title","type":"text","props":{"text":"Hello $&"},"children":[]}}]}'
flightdeck canvas stream CANVAS_ID < commands.ndjson
flightdeck canvas export CANVAS_ID --out DIR          # DIR/canvas-CANVAS_ID.archive.json, however large
flightdeck canvas export CANVAS_ID > canvas-export.json   # only while the archive is small enough for one reply
```

`read` and `export` work with Canvas disabled and never start an engine. Both stay inside the local control transport's one-line bound (4 MiB per message, `FleetLineFramer`), which
this change did not raise: `read` returns the journal one bounded page at a time (at most 128 events and about 1.5 MB of event bodies; `page.nextAfter` is the `--after` of the next
page, null at the end), and `export` returns the archive inline only up to about 2 MiB, otherwise refusing `export_too_large` and pointing at `--out`. `--out DIR` writes the same archive
(`storageVersion` 2: journal, request index, snapshot references, every referenced blob, outbox and receipts) to `DIR/canvas-ID.archive.json`: `DIR` must be absolute, is created if absent,
is never a followed link, and must be empty or hold only an earlier archive of this canvas; the bytes go to a temporary file in `DIR` and replace the final name only when complete. The
archive is a consistent prefix up to the head sequence at its start, written off the main actor in pages, so a large canvas does not stall the app. Because it writes to disk, it needs
more than a read-only local-control scope.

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

The built-in `apple-kit-1.4.0` supplies semantic SwiftUI-style names with bounded AppKit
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
not measured in Task 11 either; this is not a performance claim.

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
A rollback frees IDs; a delete retires them. An explicit `remove` tombstones its IDs permanently, but a restore
(and history select, undo and branch adoption, which are rollbacks too) leaves the IDs it removes untombstoned,
so an agent comp retry can restore to its base checkpoint and stream the same IDs again. Exactly these records keep a
removed ID tombstoned: every node ID of a checkpoint made by `checkpoint.create`, plus every node its dependencies reference (external and inherited cross-node edges, which are not in its node set), on any branch; an annotation's `nodeId` and its
`fallback.ancestry` IDs; and a sent comment's selection node and its threads' `nodeId` and ancestry (the delivery
outbox's frozen contexts). The before/source captures history takes of itself (the `history-` checkpoint
records restore, history and undo commits make) never reserve IDs: this is an explicit exception, approved by the maintainer as "Bookkeeping,
not public" (rollback-ids brief, Ruling 2). They are rollback bookkeeping and are not public. Every entry point that takes a checkpoint ID
refuses one with `checkpoint_internal`: the engine's `previewRestore`, `inspectCheckpoint`, `exportCheckpoint`, `restore.apply`, a
feedback context's `checkpointId` and a new checkpoint's `parentCheckpointId`; the shell commands `restore.preview`,
`checkpoint.inspect` and `checkpoint.export`; and native control and the CLI (`canvas apply`, `canvas export-checkpoint`, `canvas snapshot`),
which forward to those and pass the refusal on unchanged. Native's verified export cache is classified before it is served: a cached folder (one a build before this rule
could have made for a capture) is served only if the engine's `checkpoint.list` names the ID, else it is refused `checkpoint_internal`, under the same
caller, ownership and engine-readiness checks as an uncached request; a user checkpoint's cache is served as before. A capture is told from a user checkpoint by its origin, not its name: the index
has no origin field, so a user checkpoint is one a `checkpoint.created` event made, and a user checkpoint whose ID happens to look like
`history-…` is an ordinary checkpoint. Undo and history apply still read their captures internally, through the event that made them. No
list, summary, history entry or export names one. Counting
them would hold every abandoned node, so no rollback could free an ID. A restore of the whole document also frees the IDs
the abandoned span (the events after the checkpoint) deleted. A scoped restore frees the IDs it removes plus the span-deleted
IDs that were inside the restored scope when they were deleted: the deletion that counts is the latest one (a freed ID can be
deleted again), located by replaying the removing command's operations in order over its pre-state, so a node moved out and removed
in one command is outside (an ID deleted outside the scope, or whose location the journal cannot establish, stays tombstoned). IDs tombstoned before the
checkpoint stay tombstoned in both. The freed IDs are recorded in the event's plan (`released`), so replay and snapshot
recovery reproduce them exactly; plans recorded without `released` replay with the earlier rule (every removed ID
tombstoned) and keep their hashes. An anchor names an incarnation of its node. An incarnation is named by the journal position of the event that made it: a mutation's
insert of the ID starts a new one, and a restore, undo, history apply or branch adoption that brings the ID back gives it the
incarnation it had in the source it restores from (the incarnation at the source checkpoint's revision). The initial document's nodes
are incarnation 0, and a removal needs no entry because only an insert or a restore can bring an ID back. An annotation is an orphan
when the node there now is another incarnation than its subject revision showed (the comment stays, tied to the removed node): a
comment on the reborn B is orphaned once undo restores the earlier A, and a late comment on A attaches again; a frozen sent selection
cannot name a node by a revision of another incarnation. Nothing is stored in the document: it is derived from the journal prefix, so
replay and snapshot recovery agree, and journals recorded earlier (which never insert an ID twice) are unaffected. A reborn ID may match an abandoned branch tip's node of the same ID in a comparison,
which is accepted: the same screen ID means the same screen.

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
rebuilds metadata from retained records; its large-history cost was measured in Task 11 and was high, and the performance round at the end of this document
removed most of it ("Performance round: recovery from a sealed snapshot").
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
the original 1.0.0 raster archive is historical and stale for current CSS. Task 11 re-ran the matrix with the
current CSS ("Acceptance, recovery and performance"): visible on macOS 15.7.2, offscreen geometry on macOS 26.5.1; current-OS visible raster and focus stayed unverified (no host).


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
and recovery budgets were measured in Task 11 ("Acceptance, recovery and performance"); these tests are correctness evidence.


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

### The real consent prompt: verified

The checklist that used to be here was the maintainer's by hand. Task 11 ran it with real input on the test Mac (see "Acceptance, recovery and performance"): the alert names the project, the build
folder and the bundle hash; Cancel is the default and a real Return selects it; a real click on Cancel denies and a new selection asks again; a real click on Allow records the exact bundle and a
restarted gate does not ask about it; a different bundle hash asks again. Not covered by that run: leaving the alert unanswered while Canvas is disabled or the canvas closes (covered by the injected-prompter
policy tests) and a quit and relaunch of the whole app.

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
decides which controls may be captured. The adapter view's placement over the shell was checked offscreen and, in Task 11, in a visible window on macOS 15.7.2 with a real click picking through it. There is no per-control history. A project whose
build needs a dev server, a service worker, cookies or storage is out of scope: the website data store is
non-persistent, and the transient APIs are not otherwise disabled. The
bundled WebKit tests ran on macOS 15.7.2 (and the delegate probe on 26.5.1, windowless). The earlier named-content-world probe was not adopted, because the DOM is shared.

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

These are measurements, not a pass, and the 40% target at equal quality is **not shown met**. Offline estimates only: one call per edit emits 12.6 to 23.4% fewer tokens by the word-count estimate
(26 to 33% fewer bytes), and all ten edits in one call emit 36.8 to 45.6% fewer by that estimate (57.1 to 61.7% by the bytes ÷ 4 proxy). Only the bytes ÷ 4 proxy, and the word-count estimate on two of the
three workloads, cross 40%, and only when the edits are batched. The quality check is that both paths end at the same modeled document (and the legacy patches reproduce its HTML): that is parity of final
bytes, not equal model reliability or rendered quality. It compares no rendered appearance and no live model, so the **equal-quality 40% target is unmeasured**. Costs that stay visible: the first-use canvas
guidance is 15,217 bytes (14,775 when measured, plus the paging and `--out` text added since) against 13,383 for the legacy guide, a cold discovery read is 131,023 bytes, and model input, cache use, retries
and output quality were not measured.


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
Canvas itself (always on), and while it is off `CanvasProvider` answers `.legacy(.rolloutOff)` without creating anything. No VisualBlockView,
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
or a pinned byte is missing or differs; the current kit is never substituted. In particular `export-checkpoint` refuses `version_missing` for **any checkpoint whose renderer is older than
the current one** (`canvas-renderer-2.5.5` today): the markup comes from this build's render plan, so a checkpoint is exportable only by the renderer it pinned, and every renderer bump makes
older checkpoints un-exportable until an exporter that runs the pinned implementation exists (FOLLOWUPS.md). Their journal, blobs and `checkpoint.inspect` stay readable. Nothing reads the live document, so later edits cannot change an export, and an export never moves a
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
where commands are sent (`CanvasAttachmentPolicy`), not by hiding controls. The SwiftUI layer is driven in a real window by `CanvasAttachmentGuiTests` (Task 11; AppKit-queued, not physical, input).

**Comments to the intake's thread.** An intake canvas's outbox destination is `{kind:"intakeThread", intakeId, threadId}` (optional `destination` on the descriptor; the app names the thread, the page cannot).
`protocol IntakeThreadInbox { func deliver(_ m: IntakeThreadMessage) throws }` is the hook; `IntakeThreadMessage` is `{intakeID, threadID, text, source:"canvas", action, canvasID, checkpointID, elementID, subjectRevision, messageID}`.
The canvas never writes `commands.jsonl`. With no inbox installed (the state of this branch) the click is refused `threads_unavailable` and nothing is queued. The drain records the receipt only after `deliver` returns;
a throw leaves the row queued and retries the same `messageID` (five generic failures end as `uncertain`; `IntakeThreadInboxError.rejected` ends as `failed`); a crash or lost acknowledgment redelivers it. That is
exactly-once only because the receiver drops a repeated `messageID`; the tests use a fixture receiver for that and cannot show P1's does. The frozen feedback context also names `checkpointId` when a checkpoint exists at the subject revision.

**Legacy HTML import.** `{"kind":"html.import","importId":"...","html":"...","title":"..."}` makes a new branch `legacy-<importId>` labeled "Imported legacy HTML: ..." holding one `ManagedHTML` node. It has no source
checkpoint and no restore or history event, so it claims no ancestry. Both steps carry event IDs derived from `importId` **and a hash of the complete submitted intent** (import ID, HTML, title, branch, label); the fork,
the first committed step, also journals the expected revision, so the import ID is durably bound to its intent before anything else commits. An identical retry, or one after a restart between the fork and the insert, finishes
the same import with its original acknowledgments (`duplicate: true` once complete). The same `importId` with different HTML or title is refused `import_conflict` whether the import completed or stopped between its steps, and
never touches the existing import's branch. An import made before this binding (event IDs without the hash) is also refused on retry, because its intent cannot be verified: use a new `importId`.

**This is the only import in the first release.** `html.import` brings in legacy markup. There is no command that restores a native archive (the file `export --out` writes) into a canvas: native archive import is deferred, not
implemented (ruling recorded in the SDD `progress.md` and `FOLLOWUPS.md`; the approved design asks for "a legacy HTML import path and an explicit export path"). The cost: an exported archive keeps every durable byte, but nothing
supported reads it back, so a lost canvas cannot be restored from one yet. A later importer needs its own design: descriptor authorization, identity remapping, missing-version handling and a semantic roundtrip test.

**Provider and fallback.** `CanvasProvider.canvas(intake:visual:)` returns `.canvas` or `.legacy(reason)` (`rollout_off`, `canvas_disabled`, `app_absent`, `engine_not_ready`, `version_missing`, `refused`) and never
fails the round. With the app socket absent the CLI exits 69 and says `open Flight Deck to make comps`.

Versions as of Task 10: `apple-kit-1.3.0` and the profiles are unchanged; `canvas-renderer-2.5.5` and `canvas-engine-1+project-1.5.0` (the validation in the shared model changed the renderer bytes; the engine gained static pages,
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

## Acceptance, recovery and performance (Task 11)

Task 11 itself added measurements and gates, not behavior: no TypeScript or engine byte changed for it (renderer 2.5.5, engine `project-1.5.0`, kit 1.3.0, ledger 78),
and Swift gained one test accessor (`CanvasControl.delivery(forTesting:)`). The review that followed found production defects in what these measurements exposed; "Task 11 fix round 1", at the end of this section, changed the engine and records the new
numbers, and the figures below are the measurements **before** that round. Everything here is a measured number or a test that ran; where a target was missed it says so. Passing suites are not the same thing as acceptance: the executed verification
suites passed, and acceptance is partial (recovery target missed, live token quality unmeasured, macOS 14 and visible macOS 26 unverified, native archive import deferred).

```sh
./scripts/test-canvas-acceptance.sh                      # typecheck + the Node crash/authority/retention/license/corpus tests
./scripts/test-canvas-acceptance.sh --corpus             # also the full 1,000-node / 10,000-event / 100-checkpoint recovery measurement (~30 min, 8 GB)
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh                  # default run: now also --delegates and --faults
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh --f2-hunt        # the F2 recovery hunt, 20 samples, one launch
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh --perf --visible # segmented latency, hidden and visible, throughput, recovery times
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh --idle           # a closed canvas and an idle stream, real timers
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh --long-boot      # a real recovery that outlasts the old 20 s deadline, then a stalled one (fails by the stall deadline)
FD_TEST_FILTER=CanvasRecoveryFaultTests,CanvasAttachmentGuiTests,CanvasArchiveTransportTests ./scripts/test-unit-remote.sh   # native faults, the attachment gate and archive/read transport, on m3
./scripts/test-canvas-gui-ui.sh   # the consent alert (CanvasGuiUITests/testTheRealAlertAsASheetAnsweredByRealClicksAndReturn and ...AsAnApplicationModalAlertAnsweredByRealClicksAndReturn), the canvas window and the adapter pick, on m3
```

**Replay corpus** (`Resources/Canvas/acceptance/corpus.ts`). The engine cannot build 10,000 events at 1,000 nodes in a practical time (a commit costs about 73 ms there and every
checkpoint replays the journal), so a writer mirrors the engine's commit step by step with the engine's own primitives and skips the per-commit replay. `corpus.test.ts` proves it writes
byte for byte what the engine commits (journal, snapshot, every blob) at a size the engine can build, and the product's `recoverCanvas` validates every event, hash and Merkle edge of what
it writes, so nothing is trusted. Measured on this Mac (Node 26.11, 128 GB): 1,000 nodes, 10,000 events (9,900 edits and 100 whole-document checkpoints), a snapshot at seq 9,900 and a 100-event tail. The writer took 164 s. **Full replay from genesis took 393.6 s and
snapshot plus tail 481.6 s** (through `CanvasEngine.open`, which also reloads every checkpoint), and the memory of the process peaked at 7.6 GB. Both end at the same state hash
(`d6c1e4c1…07cfb`), the same 10,000-entry request index; `hashesEqual` and `requestIndexEqual` are true (`task-11-corpus.json`). **The 2 s target is missed by about 200x.**
Why, each measured or read from the code (the first three are what fix round 1 below changed; the rest remain): every event costs O(nodes) in validation and tree hashing (about 14 ms per event at 1,000 nodes; a commit is 73 ms p50 and 100 ms p95 there, `task-11-engine-cost.json`); `replay` retains the state of every revision (`states`), which is the 7.6 GB;
a snapshot carries the whole journal and recovery validates it again, so snapshot plus tail is slower than full replay here, not faster (at 200 events and no tail the same ratio was 1.9x: 2.56 s against 4.93 s); and a checkpoint, restore, annotation or feedback
commit replays the whole journal to validate its candidate (0.62 s at 50 events, 1.19 s at 100, 1.76 s at 150 and 2.39 s at 200; by extrapolation of that per-event rate about 2 minutes near 10,000, which was not measured by a completed production submit at that size). Task 11 changed nothing for this; fix round 1 did.
In real WebKit on the test Mac, a lost web process to a ready engine took 115 ms for an empty canvas (the replacement shell had loaded 18 ms after its navigation started, so the process start and the shell's load are not the cost), 2.8 s for 60 nodes and
301 events, 4.0 s for 300 nodes and 153 events and 5.0 s for 1,000 nodes and 70 events: the time is replay, and per event it is O(nodes) (9, 26 and 70 ms).

**Crash matrix.** `acceptance/faults.test.ts` (engine, fault-injecting host) and `--faults` in the WebKit harness (real WebKit, real SQLite) run one workload (edit, checkpoint, edit, restore or edit)
unfaulted and then with a fault at every step, and compare the committed journal bytes, the final state hash and the acknowledgment the original retry receives:
before the native append (nothing durable, the retry commits with the control's acknowledgment), after commit and before acknowledgment (durable, unpublished, the retry returns the original
acknowledgment as a duplicate and appends nothing), after publication (a new engine recovers the same hash), during recovery (Node: interrupted at `load` and at several blob reads. WebKit: the replacement is killed while its first journal read is held, unanswered, at the native bridge, so the kill is at a known point of replay, not a race), and during engine replacement (a command in flight when the lease is replaced, both when it had committed and when it had not). `CanvasRecoveryFaultTests`
adds the native storage side: rollback at COMMIT, a retry across a process restart, a replacement landing between the writes and COMMIT, a stale lease refused for appends and blobs, and two writers
over one journal committing exactly one of two requests for the same base. The Node matrix is 21 tests (5 steps x 3 faults, recovery interrupted at four depths and at `load`, two replacements, a stale lease, two writers on one lease and a command queued behind a recovery) and the WebKit matrix is 4 steps x 3 faults plus a second loss during recovery and replacement at 0, 2, 6 and 25 ms; every one equals
its control. The WebKit run also observed, for the replaced engine's in-flight command, both outcomes (committed, so the retry is a duplicate with the original sequence; not committed, so the retry commits it).

**Authority and readiness.** A stale lease cannot append (storage refuses `lease` before dedup, so even a retry of a committed request needs the current lease); an old callback cannot publish
(the replaced engine's candidate is never published, and its bridge call is refused); two views have one writer (the coordinator issues one lease; two storages over one folder and a same-lease
race commit exactly one); mutation is refused until the engine is ready (`engine_not_ready`, no queue; the lifecycle mutation script still kills its mutants).

**Export, import, retention.** An export carries every journal row, the request index (with each original command and acknowledgment), snapshot references, every referenced blob and the
notices, and replaying an export's requests into an empty store through the public API reproduces events, requests, snapshots, references and blobs exactly. An export taken while commits are
in flight is a consistent prefix. There is **no importer and no collector in the product**: nothing deletes a blob or an event (a test asserts the storage sources contain no delete), so
in-progress exports are protected because collection does not exist. A checkpoint whose kit or renderer version this build does not ship is read-only with the version named; mutations are
refused `missing-version`; reads, `checkpoint.inspect` and retried commits still work; and a test shows no event, request or blob changed. Every snapshot an engine wrote still recovers the same state.

**Targets** (proposed budgets, reported as measured):

| Target | Measured | Verdict |
|---|---|---|
| Small visible update, p95 < 100 ms, producer to next frame | macOS 15.7.2 test Mac, window 1000 x 720, 40 samples per size: **17 ms** at 60 nodes (max 42), **34 ms** at 300 (max 62), **67 ms** at 1,000 (max 107) | met at p95; one of 40 samples at 1,000 nodes was over 100 ms |
| Recovery < 2 s excluding compilation | before fix round 1: corpus 394 s and 482 s; in WebKit 115 ms empty, 2.8 s (60 nodes, 301 events), 4.0 s (300, 153), 5.0 s (1,000, 70). After: corpus 134 s and 149 s (Node), 27.9 to 31.5 s for 1,000 nodes and 1,510 events in WebKit; 1.5 s (60 nodes, 301 events) and 2.8 s (1,000, 70) | **missed** at every measured size above an empty canvas; an estimate from the 60-node per-event rate puts the 2 s line near 220 events of a 60-node document, which is an extrapolation, not a tested boundary |
| >= 40% fewer repeat-edit output tokens at equal quality | not measured with a live model. The offline estimates (below, "Measured costs") are 12.6 to 23.4% fewer emitted tokens per separate edit call by the word-count estimate (26 to 33% fewer bytes) and 36.8 to 45.6% batched in one call (57.1 to 61.7% by the bytes ÷ 4 proxy), with no rendered-quality comparison | **unmeasured**; a live trial needs balanced multi-trial runs of the three registered workloads with raw outputs and an equal-quality renderer comparison, and was not run |

Segments (p50 / p95 ms; `task-11-perf-m3.full.log` has all of them). Producer to TS validation is the engine's own work before it posts the append; commit is the page's round trip to Swift (native handler alone in brackets);
publication is TS state publication plus the preview patch; frame is the next `requestAnimationFrame` after publication, which in a window that is not on screen **never fires** (reported as suspended, never as zero).

| Nodes, view | validation | commit [native] | publication + preview | next frame | total |
|---|---|---|---|---|---|
| 60, visible | 3 / 4 | 2 / 3 [1.7 / 2.0] | 3 / 3 | 9 / 10 | 17 / 17 |
| 60, hidden (no window) | 9 / 11 | 4 / 5 [3.3 / 3.8] | 5 / 5 | suspended | n/a |
| 60, window closed | 9 / 10 | 5 / 5 [3.4 / 3.9] | 5 / 6 | suspended | n/a |
| 300, visible | 12 / 14 | 2 / 3 [1.5 / 2.1] | 6 / 8 | 11 / 14 | 33 / 34 |
| 300, hidden | 27 / 29 | 3 / 4 [2.2 / 2.6] | 8 / 9 | suspended | n/a |
| 1,000, visible | 39 / 44 | 2 / 3 [1.7 / 2.5] | 16 / 18 | 7 / 9 | 66 / 67 |
| 1,000, hidden | 60 / 65 | 2 / 3 [1.8 / 1.9] | 17 / 18 | suspended | n/a |
| 1,000, window closed | 61 / **190** | 3 / 8 [1.9 / 5.2] | 17 / **67** | suspended | n/a |

A hidden view is slower than a visible one (the engine's own validation 2 to 3 times, and a heavy tail after a window is closed) and shows no frame. The native durable commit is 2 to 4 ms in every case; the work is in TypeScript.
Hidden throughput, 100 back-to-back small commits with no frame or timer in the loop: 173 commits/s at 60 nodes, 54/s at 300 and 9/s at 1,000 (visible: 164, 51 and 18). A first run that waited 50 ms for a frame between commits in a hidden page measured 0.7 commits/s
(1.4 s per commit) at 300 and 1,000 nodes; a rerun without that wait did not reproduce a timer delay (ten 50 ms timers took 51 to 61 ms hidden). Hidden-page timer throttling by WebKit is therefore real in at least one run and
not explained; the engine commit path uses no timer, but the adapter's one-second recovery watch and the preview's 5 s call timeout do. **Idle:** a closed canvas keeps its engine (same lease, ready, unchanged after 62 s hidden), and no
idle eviction of an engine exists (the spec says it may). The stream registry evicts an idle producer by itself: after 62 s of silence the next chunk was refused `stream_unknown` in 13 ms, and the sweep runs only when an envelope arrives.

**Keyboard, IME and state.** Chrome specs (`kit`, `renderer`, `restore`, `annotations`, `history`, `shell-restore`) and the WebKit harness's `--composition-race`, `--restore-ack`, `--history` and
`--feedback` modes cover keyboard paths, composition deferral and catch-up, dirty-value and caret retention and restore of captured state. They validate the same TypeScript the Node tests do;
the WebKit modes are what show it in a real WebKit.

**GUI gates, on the dedicated Mac (macOS 15.7.2) only.** Three things were checked with the window server's own input, through an XCUITest that launches a small app built from the production Canvas
host files (`scripts/test-canvas-gui-ui.sh`, `CanvasGuiUITests`; the Flight Deck app is not the app under test because under UI-test isolation it has Canvas off and no control socket):
- **The consent alert.** Production `CanvasAdapterAlertPrompter` and `CanvasAdapterConsentGate`, as a sheet on a key window and as an application-modal alert, answered by a real click on Cancel
  (denied, nothing recorded), the real Return key (selects the default button, which is Cancel: denied, nothing recorded), a real click on Allow (recorded; a new gate over the same store, a
  restart, allows it without asking) and a real click on Cancel for a different bundle hash (asked again, denied). Both variants pass. The alert names the project, the build folder and the
  bundle hash, Cancel is the default and Allow has no key equivalent. Screenshots: `task-11-gui-screens/` in the SDD folder (they show the whole screen of the test Mac, including unrelated windows).
- **The canvas window.** A real titled window, inside the screen, key, listed by the window server; a script's `click()` on Send comments commits nothing (it is not a trusted event), and a real
  click on it commits one `feedback.sent` event and one queued outbox row, with no handoff to an offline receiver. At the default 1000 x 720 window the comments panel is below the fold of the
  300 pt sidebar: the test scrolls it with the wheel, as a user must.
- **The isolated adapter.** In the visible window, inside it, and a real click on the project's own Save button while picking picks node `save`. The adapter's page is not in the accessibility tree a UI
  test sees, so that click is at a point the app reported, not at an element.

The SwiftUI `CanvasAttachmentView` is exercised in a real window by `CanvasAttachmentGuiTests` (native unit suite, on the test Mac): the representable, read-only, edit (pick, type, Replace, Save), annotate
(pick, type, Comment), back to read-only and five rapid flips, with the order of SwiftUI's calls into `updateNSView` read from the picker's navigation delegate: every load after a mode change
carries that mode's JavaScript setting, the picker script count follows the mode, and after rapid flips the last load and the script count match the final mode. **Its input is not physical:** a
process started over ssh there may not post events (`CGPreflightPostEventAccess` is false, `AXIsProcessTrusted` false), so clicks and keys are queued to the application and delivered by
`sendEvent`, which runs the real hit testing and tracking but not the window server. Typing that cannot reach a focused field falls back to calling the text editor's `insertText` directly (with programmatic selection and focus
help), so it does not verify hardware keyboard routing. The navigation-delegate observations are an indirect proxy for the order of SwiftUI's `updateNSView` calls, not a trace of each call. SwiftUI's buttons are neither `NSButton`s nor in an in-process accessibility tree, so Replace, Comment and Save
are clicked where the laid-out text field and web view put them, and each click is verified by the command the model then sent.

Not done: macOS 14 (no host) and a visible window on macOS 26 (the only macOS 26 machine is the developer's, where nothing may open a window): kit geometry on 26.5.1 is offscreen only, and focus,
raster and native-effect fidelity on the current OS is unverified.

**Navigation delegates.** `--delegates` observes every production policy callback (`CanvasWebView`, the adapter's action and response, the snapshotter's loader, the attachment picker) at the
Objective-C level and records class, selector, URL and decision; a control run forces `.allow` and shows the navigation then reaches the network layer, so the delegate, not the CSP, is the barrier.
Results: on the test Mac's own Xcode 26.3 build, and on a **Release-style (`-O`) harness built here with Xcode 26.6 (Swift 6.3.3, macOS 26.5 SDK, Swift 5 mode) and run on the test Mac**, every probed class exposes its policy selector to Objective-C and is called: the shell
`CanvasWebView` (`decidePolicyForNavigationAction:decisionHandler:`), the adapter instance (action and response), the snapshotter's loader and the picker (the preferences spelling). Out-of-scope navigations (a script setting `location.href` to https, a meta refresh to https from a
script-less export page, an ftp URL, a picker page navigating itself) were each cancelled by the delegate's own decision, the view did not move and the network layer never saw them; with the delegate forced to allow, the https navigation of the shell and the adapter reached the
network layer (`NSURLErrorDomain -1003`, `WebKitErrorDomain 104`), so the delegate was the barrier, not the CSP or a content rule. **No second spelling was needed: the old `decidePolicyFor` spelling of `CanvasWebView` and `CanvasProjectAdapter` is called on this SDK.**
The same binary on macOS 26.5.1's WebKit here (windowless) passes every gate except the two forced-allow controls, which could not reach the network from this sandboxed shell; those controls are proven on the test Mac only.
Logs: `task-11-delegates-sdk26.log`, `task-11-delegates-sdk26-local.log`.

**Kit matrix.** Re-run with the current CSS (`kit.css` hash `c840a112…`, kit 1.3.0): 480 geometry comparisons with zero failures on **macOS 15.7.2 in a visible window** (`macOS-15-v2`, 1x and 2x rasters, light and dark, inactive/active/disabled/selected/pressed/focus; `task-11-kit-evidence-mac15/measurements.json`) and on **macOS 26.5.1 offscreen**
(`macOS-26-v2`, geometry only; `task-11-kit-evidence-mac26`). CSS `focused` and `pressed` remain synthetic reference states, Stepper width is excluded, and there is no native Liquid Glass or window-server material: the gaps listed in the measurements are unchanged. macOS 14 and a visible macOS 26 run were not possible.

**Licenses.** `acceptance/licenses.test.ts` builds the runtime bundles in memory and requires exactly zod 4.6.7 and @noble/hashes 2.0.1 (both MIT) as inputs, Puppertino CSS (MIT, pinned
by hash), their full license texts in the shipped `NOTICES.txt`, no font or symbol file and no `@font-face` in the shipped bundle, and no new runtime dependency without a review.

**Release candidate (not deployed).** A Release build of this tree (`xcodebuild -configuration Release`, with `FD_HOSTD_RELEASE_BASE_URL` and `FD_HOSTD_INSTALLER_SHA256` set on the command line to the published `hostd-v0.1.0`
values, so the local, non-reproducible `build/hostd-release/installer.xcconfig` digest is not embedded) succeeds; its `Contents/Resources/production` is byte-identical to `Resources/Canvas/production`, all 11 manifest hashes match,
nothing but the allowlist ships (no gallery, sources, `node_modules`), it is codesigned and has no debug dylib, and its `Info.plist` pins the same installer digest as the installed app. Deploying it is a separate step through
`scripts/swap-release.sh`, run detached and only on the maintainer's say. The merge with `master`, which now carries the features the installed app used to get from an uncommitted tree, is described in the Task 11 report.

### Task 11 fix round 1 (whole-branch and Task 11 review findings)

Versions: renderer `canvas-renderer-2.5.6` and engine `canvas-engine-1+recovery-1.0.0` (the renderer bundle shares the protocol schemas the engine changed); `apple-kit-1.3.0` and the profiles are unchanged; two ledger entries were
appended (80) and no earlier one changed. The engine's journal format, event kinds and request hashes are unchanged: a journal written by the previous engine recovers under this one.

- **Snapshots are compact and never block a commit (I3).** A periodic snapshot (every 100 events) used to embed every retained event and request, so a canvas of ~200 KiB edits could not commit its 100th event (the blob exceeds 16 MiB, and every later
  command carried the same prefix). A snapshot is now `{state, stateHash, initialHash, throughSeq, journalDigest}`: the head state plus a digest chained over every journal event through `throughSeq`. The journal itself lives only in SQLite.
  Recovery verifies the digest and the state hash against its own replay of the stored events, so the snapshot is a checked anchor, not a way around replay (and therefore no longer shortens recovery). If a snapshot cannot be written (size, disk), the engine skips it,
  records the skip (`engine.snapshotStatus`: sequence and reason) and commits the event anyway. Snapshots from the previous format (which embedded the journal) are ignored on recovery: the journal is complete in storage.
- **A commit names a bounded number of blobs (I2).** The snapshot boundary used to add every retained checkpoint's blob references to the append (two legal 600-node checkpoints made 1,200 references, over native's 1,024, at sequence 100, permanently).
  Each checkpoint's references are recorded when it is committed and storage keeps them; nothing re-lists history. TypeScript (`MAX_APPEND_BLOB_REFS`, also in the append schema) and native (`CanvasAppendRequest`) both bound one append at 1,024, and
  TypeScript refuses first and cleanly (`bounds`, nothing written) when a single command genuinely needs more (a checkpoint of more than about 1,000 nodes).
- **Recovery is its own lifecycle (I1).** Boot no longer shares the 20 s command deadline. Recovery is one streaming pass over the stored journal in pages of at most 128 events (and 4 MiB; `events` bridge method), each event hydrated and replayed exactly once, with a
  heartbeat to the host after every page and at least every 2 s (`recoveryProgress`). The web view's 20 s timer for boot is a **stall** timer that every authorized bridge call re-arms; silence for 20 s is still fatal (`engine_timeout`, "no progress", and the journal is intact),
  and a revoked lease refuses the next page or heartbeat, which is how the coordinator cancels a recovery between batches. Document states are not retained per revision (one keyframe every 32 events; any revision is rebuilt on demand), the history projection and the
  replay bookkeeping are incremental, and a checkpoint, restore, annotation, feedback, fork or history commit validates against a cheap fork of the validated journal and keeps it only after storage acknowledges it, instead of replaying from genesis.
  Provenance, hash, Merkle and restore-intent checks are the same code and run for every event.
- **`html.import` is bound to its intent (I5)**, above.
- **Archive export and journal reads fit the transport (I4)**, in the CLI section above: `export --out DIR`, `read --after/--limit`, `export_too_large`, written off the main actor, available with Canvas disabled. The 4 MiB transport bound was not raised.

Measured after the fix (same corpus and machines as above; `task-11-fix1-*.log/json`):

| Measurement | Before | After |
|---|---|---|
| 1,000 nodes, 10,000 events, 100 checkpoints, recovery (Node, `CanvasEngine.open`) | 393.6 s full replay, 481.6 s snapshot + 100-event tail | 133.7 s (genesis snapshot), 149.3 s (snapshot at 9,900); same state hash, same 10,000-entry request index |
| Peak memory of that process | 7.6 GB | 3.0 GB (it also holds the writer's host and bundles, so recovery alone is lower) |
| Checkpoint commit at 1,000 nodes, 50 / 100 / 150 / 200 events of history (Node, in-memory host) | 0.62 / 1.19 / 1.76 / 2.39 s | 97 / 91 / 94 / 97 ms |
| Document reductions for a checkpoint / comment / edit at 20 and at 160 events of history (real bridge and SQLite) | 111 → 251 for a checkpoint (grows with history) | 50 / 2 / 5, identical at both lengths |
| Reductions to open 231 events (real bridge and SQLite) | 784 | 273 |
| Real WebKit, 1,000 nodes, 1,510 events, 10 checkpoints, web process lost to ready engine (m3, macOS 15.7.2) | cannot complete past the 20 s deadline | 27.9 to 31.5 s, became ready, state hash equal |
| Real WebKit, lost web process to ready engine (m3, macOS 15.7.2, 3 runs each) | 60 nodes / 301 events 2.8 s; 300 / 153 4.0 s; 1,000 / 70 5.0 s | 1.50-1.51 s; 1.87-1.89 s; 2.76-2.89 s (the 2 s budget now met at the first two, missed at 1,000 nodes) |
| Real WebKit, a recovery that outlasts the old deadline (1,000 nodes, 1,510 events; two runs) | could not become ready | 27.9 s and 31.5 s kill-to-ready, ready, state hash equal; a recovery whose journal read is held with no reply fails after 20.2 s of silence (`engine_timeout`, "no progress") and the next start recovers the same journal |

What is not fixed: every event still costs O(nodes) to validate and hash, so recovery is O(history x nodes) and the 2 s budget is still missed by a wide margin on large histories. Trusting a verified snapshot to skip the prefix would remove the cost and also the replay
validation the reviews required, so it was not done. These are measurements on one machine per row, not a bound on other histories.

### Task 11 fix round 2 (production review of fix round 1)

Versions: renderer `canvas-renderer-2.5.7` and engine `canvas-engine-1+recovery-1.1.0` (the renderer bundle contains the engine's commit code); kit and profiles unchanged; two ledger entries appended (82), none edited. Journal format, event kinds and request hashes are unchanged.

- **A restore names only the blobs storage has not seen (F1).** A checkpoint accepted at about 1,000 nodes could become unrestorable once about 100 of its leaves changed: the restore appended the target's whole reference set plus the before-image's, over the 1,024 bound.
  Native references are insert-or-ignore and never pruned, so the engine now drops from an append's references every blob that an acknowledged checkpoint already names (`retainedBlobRefs`, derived from the committed checkpoint index, replaced only after a commit or a reload). The before-image is still captured and written in full, undo and the archive are unchanged, and the cap
  and history are untouched. A single command that genuinely adds more than 1,024 new blobs is still refused before anything is written.
- **A `read` page is bounded by the frame it travels in (F2).** The reply is JSON that the transport encodes again as one String, so quotes and backslashes escape twice: a 2.6 MB event body is a 5.2 MB frame. `read` now measures the real `canvas` frame (`CanvasControl.wireSize`) against `readWireLimit` (the 4 MiB cap less 4 KiB) and halves the page until it fits.
  A first event that cannot fit alone is refused with a small `read_event_too_large` that points at `export --out`; the global transport cap is unchanged.
- **The archive writer pins its output directory (F3).** `export --out` checks the folder, and a swap of the folder or any ancestor for a symbolic link between that check and the write used to redirect the archive (`O_NOFOLLOW` guards only the last component). The folder's device and inode are recorded at the check; the writer opens it without following a link, requires the same identity,
  and then creates, publishes (`renameat`) and cleans up (`unlinkat`) only through that descriptor. A changed path is refused (`out_unavailable`) and an earlier archive is left as it was. The test seam is `CanvasArchiveWriter.write(... beforeOpen:)`. The same pin was then extended to checkpoint export and snapshots: `CanvasConfinedFolder.place` enters sub-folders with `mkdirat`/`openat(O_NOFOLLOW)` and publishes each file with `renameat` through the pinned descriptor (seam `beforeOpen:` on `place` and `CanvasExportWriter.write`).
- **The real `flightdeck` process is tested against the service (E1).** `CanvasArchiveTransportTests` runs the built CLI binary against a real `FleetService` and control socket in front of `CanvasControl` with Canvas disabled: an archive over 4 MiB through `export --out`, a paged `read` visiting every sequence once, the inline-export refusal and the oversized-event refusal, all by exit status and stdout/stderr.
  The committed journal is appended through real storage rather than by an engine, and the app's windows, sessions and providers are absent.

### Task 11 fix round 3 (whole-branch review of fix round 2)

Swift only: no engine or renderer byte changed, so versions (renderer 2.5.7, engine 1.1.0) and the pin ledger (82) are as in fix round 2.

- **A failed export removes only what it made (R1).** The failure cleanup of `CanvasExportWriter` no longer removes by path or empties the folder. `CanvasConfinedFolder` records the device and inode of every file and sub-folder its `place` calls make, and `rollBack()` removes exactly those through the pinned descriptor, only while the entry under the name is still the recorded one. A sub-folder, and the output folder itself when this open created it, go only if they are empty by then (`unlinkat` with `AT_REMOVEDIR`, parent entered by descriptor, identity checked). Anything else, such as another actor's entry in a reused empty folder or a replaced ancestor's contents, is left: a partial result is preferred to a deletion that cannot be proven to be ours. Folders made above `--out` by `createDirectory` are left in place.
- **`read` bounds engine metadata on its own (R2).** `registration.engine` carries what the engine reported about itself (for example a saved `history.preview` reply, megabytes). Over `CanvasControl.engineInformationLimit` (64 KiB) it is replaced by `{"omitted":"too_large","bytes":N}`, so metadata can never be the reason a reply does not fit. The page trim handles zero, one and several events explicitly (no unchecked index); a zero-event page that still did not fit would be refused with a small `read_too_large`. The same bounded metadata is returned by every operation that carries it (`status`, `open`, `create`).
- **Test evidence is attributed to the tree it ran on.** The 7,829-case full native run recorded in the fix round 2 report ran **before** the `place` extension; the checks after it were the targeted 69 tests and a WebKit default run. Fix round 3 has its own full native run.

## Performance round: recovery from a sealed snapshot, and edits that cost what they change

Engine `canvas-engine-1+recovery-1.2.1` and renderer `canvas-renderer-2.5.9` (the renderer bundle contains the engine's reduce and hash code); two ledger entries appended (84), none edited. The journal format, event kinds, request hashes, revisions, tree hashes, scope hashes, journal digests and checkpoint hashes
are byte for byte what the previous engine computes for the same history. The `canvas.*` interfaces Flight Control Planning v2 consumes did not change: the only wire additions are optional (`snapshot.journalDigest` on an append's reference, `snapshot.sealed` on a loaded bundle, both absent for an unsealed snapshot).

**Part A: an edit costs what it changes.** Document states are structurally shared (`src/engine/tree.ts`). A state the engine produced, or adopted from validated input, is deeply frozen and registered; it carries a parent index (replacing `parentOf` scans and subtree walks for scope and
cycle checks) and a cache of each node's subtree encoding and hash. `reduce` copies the node record shallowly, copies a node on first write, drops the cached encoding of every node on the ancestor path of each change, validates the input once (and only when it did not come from the engine), and
re-checks after each operation exactly what the whole-document `validateDocument` would have objected to (the changed nodes against the node schema, and the screens declaration), so every refusal is the same refusal in the same order. The tree hash is the hash of the *nested* canonical encoding, so it cannot be a Merkle combination
of child hashes; it is computed from cached per-node encodings and one sha256 over the result, which is the floor for a byte-identical revision (about 1 ms at 1,000 nodes). The tree hash `reduce` computes is the one the replay's revision record reuses. The whole-document `stateHash` is computed only when a snapshot is written.
A document that is not registered (initial state, import, snapshot state, a restore or history result, anything a caller built) takes the full validation path and is copied in before it is edited; callers never share a node with the engine, and the engine's own states cannot be written to (a write throws).
Remaining per-command O(nodes) work is pointer-sized: the shallow copy of the node record and of the parent and cache maps (tens of microseconds at 1,000 nodes).

**Part B: recovery starts from a sealed snapshot.** The trust model, as implemented:
- **Native seals.** An authorized, leased append that carries a snapshot reference commits first; then, with the storage lock still held and the writer's authority re-checked, native computes HMAC-SHA256 over `{purpose, canvasId, sessionId, throughSeq, snapshot hash, engineVersion, schemaVersion, journalDigest}` (sorted-key JSON, domain-separated) with a per-install key in its own file (`<canvases>/.snapshot-seal-key`, 0600, not the export record's key) and stores it with the snapshot row (`CanvasSnapshotSealer`, `CanvasStorage.sealSnapshot`; schema version 3 adds the `seal` column and old rows read as unsealed). A stale lease, a refused, duplicate or rolled-back append, and a canvas switched off never produce a seal. The archive format is unchanged: seals are never exported.
- **Native verifies on load.** `CanvasStorage.load` recomputes the seal from this canvas's own identity and the stored reference (constant-time compare) and reports `sealed: true` in the bundle only if it matched; the blob store has already refused snapshot bytes that do not hash to their name. The engine never sees the key.
- **The engine still checks, without reducing:** identity, `validateDocument` on the snapshot state once, `hashJson(state) === stateHash`, and the journal digest, by streaming events 1..`throughSeq` into the same `chainDigest` it always computed (`Replayer.absorb`); it must equal the sealed one. Events after `throughSeq` are fully reduced and validated, as before.
- **Fallback, not failure,** for a snapshot that is unsealed, has a seal that did not verify, is a legacy format or another engine version, or whose journal digest the stored events do not reproduce: recovery replays the whole journal as before and reports why (`CanvasEngine.recoveryStatus`, also in the shell's `inspect()`). A snapshot whose seal verifies but whose identity, state hash or head does not hold, or which carries captures no event could have produced, is corruption and still fails closed.
- **After a long full replay** (128 or more reduced events) the engine attaches a snapshot to the next commit, through the normal leased append, so the next open starts from it. An opened-and-never-edited legacy canvas therefore stays slow until its first edit.

**Bookkeeping: option (b), with one exception.** While streaming events 1..`throughSeq` the digest pass also rebuilds everything that needs no document: sequence and identity checks, request and event-ID dedup (every request, including those before the snapshot, is acknowledged as a duplicate exactly as after a full replay), resources, actions and dependency registrations, checkpoints (hydrated from their blobs), scoped heads, annotations and their versions,
the history projection and the revision index. What needs past documents is built lazily by replaying from genesis with `advance` the first time something asks for a state, a revision record or a keyframe from before the snapshot (`Replayer.materialize`); nothing waits for it, and its result must equal the snapshot state or the snapshot is refused. The exception is the captured control state: it is filtered against every intermediate document, so a snapshot carries it
(`captured`, absent when empty, validated against the snapshot's own document and against the events that could have produced it).

**Checkpoint hydration shares proof.** Checkpoints share most of their content-addressed blobs; one recovery now reads, hashes and parses each distinct blob once (`BlobVerification`) instead of once per checkpoint, and each checkpoint still gets its own copy of the nodes it holds. At 1,000 nodes with a checkpoint every 150 events this took hydration from 4.2 s to 0.8 s in real WebKit.

Measured (Apple M5 Max, Node 26.11, idle; `Resources/Canvas/bench/recovery.ts`, `perf-round-bench-*.log`), 1,001 nodes, a one-leaf text edit per event:

| | before (7a185d69) | A only (unsealed full replay) | A + B (sealed) |
|---|---|---|---|
| submit per edit | 33.4 ms | 2.9 ms | 3.0 ms |
| recover 300 events | 3,619 ms | 326 ms | 47 ms |
| recover 1,510 events | 18,283 ms | 1,478 ms | 166 ms (1,500 absorbed, 10 reduced) |
| 101 nodes: submit / recover 1,510 events | 3.4 ms / 1,833 ms | 0.6 ms / 270 ms | 0.5 ms / 97 ms |

Real WebKit on the test Mac (macOS 15.7.2, `--long-boot`, 1,000 nodes, 1,510 events, a checkpoint every 150): web process lost to ready engine **28 to 32 s before, 3.6 s with Part A alone, 1.8 s with a sealed snapshot** (engine 1.7 s of it: read 0.46, hydrate 0.78, digest pass 0.37). Task 11 corpus (1,000 nodes, 10,000 events, 100 checkpoints, Node): full replay 393.6 s before, 133.7 s after fix round 1, **17.2 s now**; sealed snapshot at 9,900 plus a 100-event tail **6.3 s** (hydrating 100 checkpoints is 3.0 s of it), same state hash
`d6c1e4c1…07cfb` and the same 10,000-entry request index as in Task 11. The 2 s target is met for 1,510 events at 1,000 nodes, sealed, in Node and WebKit; it is **not** met for a 10,000-event, 100-checkpoint journal (6.3 s).

**Follow-up: checkpoints verified after ready, a cheaper digest pass, a head snapshot without an edit.**
- Recovery from a sealed snapshot no longer loads the checkpoints of the prefix before ready. Their records are in the journal events the digest pass proves; their blobs are read and verified afterwards, one checkpoint per turn of the event loop (`CheckpointHydrator`), and every field that comes out of a blob (`nodes`, `dependencies`, `interaction`, `treeHashes`) refuses with `verifying` until a checkpoint has passed `loadCheckpoint`, so nothing unverified is readable. A restore or history step in the journal loads the checkpoint it starts from during recovery (the history projection walks its tree), as does the newest checkpoint (the read-only decision). `CanvasEngine.verified()` resolves when all are verified or rejects with why one failed, for as long as that checkpoint is asked for; previews, restore, history, inspect, export and new checkpoints wait for it by themselves, plain edits do not need it, `historyViewPartial` draws what is verified and says how many it left out, and the shell redraws the history panel when verification ends.
- Loading a checkpoint is cheaper everywhere: node blobs, their subtree encodings and tree hashes are computed once per distinct blob (a blob fixes its whole subtree), a node blob is one frozen node shared by every checkpoint that names it, edges and manifests are compared structurally instead of re-encoded, and the whole-document validation became the per-node schema check plus the root's screens declaration.
- The digest pass encodes less: strings are encoded once (bounded memo), hex comes from tables, and events that came out of the envelope schema skip the second validation pass in `hashJsonTrusted`; bytes are unchanged (`test/canonical-equivalence.test.ts` against the previous encoder).
- A canvas that is opened after a long full replay and never edited gets its snapshot at once: the engine writes the blob and calls the leased `recordSnapshot` bridge method, which native accepts only with the current lease, writes enabled, a stored blob and `throughSeq` equal to the head, and seals exactly as an append does (`CanvasStorage.recordSnapshot`). No event is appended; a refusal leaves the snapshot to the next commit.

## Flows, the exported player and Play mode

Engine `canvas-engine-1+recovery-1.3.1`, renderer `canvas-renderer-2.6.1`, kit `apple-kit-1.4.0` (1.3.0 / 2.6.0 were recorded first; the review fixes moved the bytes; the catalog gained `navigate`, the kit CSS a pointer cursor for flow links and the `[data-fd-off]` rule); three ledger entries appended, none edited.
As with every renderer bump, checkpoints pinned to `canvas-renderer-2.5.9` or older are not exportable by this build (`version_missing`; see Export one checkpoint above): their journal, blobs and `checkpoint.inspect` are unchanged.

Engine `canvas-engine-1+recovery-1.4.4` and renderer `canvas-renderer-2.6.6` (the renderer bundle contains the engine code): rollbacks free the IDs they remove, and a scoped restore also frees the IDs the span deleted inside its scope (see Checkpoints and restore). 1.4.0 / 2.6.2 and 1.4.1 / 2.6.3 were recorded first, and the review fixes (current-lifetime and in-order deletion location, dependency-target reservation, incarnation-aware anchors) moved the bytes again; history captures became internal (`checkpoint_internal`); incarnations follow what a restore brings back; ten ledger entries appended (93 to 103), none edited. Restore and history plans gain an optional `released` list; journals recorded earlier have none, replay with the earlier rule and keep their revisions, state hashes and journal digests (`test/fixtures/restore-old-rule-v1.json` was recorded at `cc81d86d`).

**`navigate: <screenId>`.** An activatable control (Button, ListRow, TableRow, Segment; the catalog has no Link or toolbar-item type, a toolbar item is a Button in a Toolbar) may name a screen. It is
validated like `nodeRefs`: the kit refuses it on any other component (`unsupported_prop`), and the render plan refuses a target that is not one of the document's screens (`invalid_navigate`; a document that declares none has one, the root). The live edit is committed and the renderer
refuses it, exactly as for every kit prop (preflight runs at checkpoint creation and restore, not per edit). For checkpoints it is a v2 node reference (`semanticNodeReferences`), so a target that is missing at capture is `missing cross-node reference` and a restore that would dangle one is a
dependency conflict; v1 reference semantics, which only validate recorded history, are unchanged. A declared screen cannot be removed while it is declared, so a flow cannot dangle in the live tree. Rendered, the control carries `data-kit-navigate`.

**`export-checkpoint --player`** (opt-in; the static `<screen>@<viewport>.html` pages and `assets/` are written exactly as before) adds `player.html`, `index.html` (the same bytes: the phone viewer opens `export/index.html` before any other page, so a player export's reply `entry` is `index.html`), `player.js` and `document.json`, and `checkpoint.json` gains `player: {entry, index, script, document, format}` (its own `entry` still names the static default page). `player.js` is one esbuild IIFE
(`src/player/player.ts`): the render plan's DOM draw plus a small player. The engine, journal, storage, bridge, history, annotation and stream modules are not in it (a test checks the bundle's inputs), nor is any `eval`, `new Function`, worker or I/O call; zod runs on its interpreter (`z.config({ jitless: true })` in
`protocol.ts`). The bundle is built before the engine bundle and embedded in `shell.js` as text (`virtual:player-js` in `build-production.mjs`), so the engine writes it into a plan without fetching code. `player.html` embeds `document.json` as an inert `<script type="application/json">` block (`<` is written `\u003c`), so
the page makes no request but `player.js` and `assets/kit.css`; its policy is the static policy with `script-src 'self'` and `connect-src 'none'`. `#<screenId>` selects the screen, `?size=<viewportId>` the viewport (unknown: the entry screen, the first viewport; the default viewport is listed first), `hashchange` is followed, and activating a flow control sets
`location.hash`. Inputs are the live controls of the plan (the same bindings as the canvas), seeded from the checkpoint's captured interaction values; they change only on the page and a reload resets them. The only frame is `<iframe sandbox="" srcdoc>` for a ManagedHTML node; `contentWindow` is never touched. An export with the player holds at most 64 files and 10 MB
(`export_too_large`, checked in TypeScript and again in `CanvasCheckpointExportPlan`, which admits exactly these four names, only when the request asked for the player, the plan names `player.html`, its entry is `index.html` and `index.html` equals `player.html` byte for byte).

`document.json` (`fd-canvas-player-1`): `format`, `checkpointId`, `treeHash`, `engineVersion`, `rendererVersion`, `entryScreen`, `screens` `[{id, title}]`, `viewports` `[{id, width, height}]`, `flows` `[{from, to}]` (derived from `navigate`, for verification), `document` (`documentId`, `revision`, `branchId`, `rootId`, `nodes`, `tombstones`), `interaction` (the captured snapshot or `null`) and `stylesheet`.

**Play mode** (Mac canvas header, "Play"): a view setting of the preview frame. Entering it ends an open history comparison first (a comparison that answers after Play was entered is not drawn, and the panel drops its plan). `PlayMode` (`src/play-mode.ts`) is handed the preview channel only, so it cannot submit to the engine. The preview shows one screen (`data-fd-off` hides the rest), a click on a flow control switches it, controls work locally, the history and comment panels are hidden and
element picking is off. Edit mode is unchanged. Tests: `test/play-mode.test.ts` (no engine, journal or head change), `browser/play.spec.ts` (the production shell sends no transport message while playing) and `browser/player.spec.ts` (the player, under the phone's policy and lockdown).
