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

The built-in `apple-kit-1.1.0` supplies semantic SwiftUI-style names with bounded AppKit
aliases: Button/NSButton, text/search/secure fields and editor, checkbox/radio/toggle,
slider/stepper, segments/popup, progress, keyed lists/tables, toolbar/sidebar/window,
sheet/popover, NavigationSplitView, stacks/forms/group boxes/text, scrolling and disclosure. See the bounded
[producer recipes](../Resources/CanvasSkill/references/kit.md). An AppKit alias is a recipe,
not an Objective-C interpreter. Unknown components, props and styles refuse the whole render
plan with diagnostics before any live DOM patch. Strings remain literal text; raw HTML,
executable string handlers, arbitrary attributes/URLs and project JS are unavailable.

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
excluded. Historical interaction-state integration remains Task5.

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
FD_TEST_FILTER=CanvasCoordinatorTests,CanvasBridgeTests,CanvasControlTests,CanvasCLITests,CanvasStorageTests ./scripts/test-unit.sh
flightdeck run --on m3 --screen -- ./scripts/test-canvas-webkit.sh
./scripts/build-ios.sh
./scripts/test-ios.sh
```

Browser regressions run headlessly in installed Chrome; the WebKit harness runs on the
paired dedicated test Mac. It compiles the production native host files and never launches
another Flight Deck app. Its private WebKit termination selector exists only in the test
harness. The kit comparison evidence records geometry and raster coverage separately. Checkpoints/
history, delivery, and project adapters remain their approved later tasks.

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

## Immutable kit dependencies and exact bytes (Task5 integration)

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
manifest's aggregate dependencyHash is also semantic. Task5 owns checkpoint metadata,
manifest serialization/blob storage, reuse/restore and missing-version read-only behavior;
no Swift checkpoint or document reducer was added. Missing versions or corrupted resources
are explicit errors, with no fallback to whatever CSS happens to be installed.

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
v2 path, never silently interpreted with new CSS. Task5 owns replay from retained blobs.
Fresh geometry and focused slider raster evidence are under `kit-evidence/review-r1`;
the original 1.0.0 raster archive is historical and stale for current CSS. Current-OS
visible raster/focus remains the Task11 gate.
