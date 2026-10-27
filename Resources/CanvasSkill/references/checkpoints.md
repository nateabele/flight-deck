# Checkpoints and subtree restore

Use the existing `canvas apply` command for these TS commands. Native code stores opaque
records and bytes; producers supply no lease or derived sequence, hashes, or snapshot blobs.

Capture an immutable authored subtree at the current revision:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"checkpoint.create","eventId":"capture-1","actorId":"producer","checkpointId":"C1","scopeId":"root","expectedRevision":"CURRENT_REVISION","label":"Before sidebar changes","parentCheckpointId":null,"capture":null}'
flightdeck canvas apply CANVAS_ID '{"kind":"checkpoint.list"}'
flightdeck canvas apply CANVAS_ID '{"kind":"checkpoint.inspect","checkpointId":"C1"}'
```

Any authored node can be a document, screen, component or element scope. A grouping parent
must be an existing checkpoint containing an ancestor of the selected root; it never means
the previous revision. Creating a child checkpoint never changes its parent's frozen manifest.
Inspect reports exact dependencies and read-only/missing-version reasons.

Obtain the current revision and scoped hash before comparing a restore:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"scope.inspect","scopeId":"sidebar"}'
flightdeck canvas apply CANVAS_ID '{"kind":"restore.preview","request":{"eventId":"restore-1","actorId":"producer","checkpointId":"C1","scopeId":"sidebar","expectedRevision":"CURRENT_REVISION","expectedScopeHash":"HASH_FROM_SCOPE_INSPECT","statePolicy":"preserve-compatible","insertion":null}}'
```

The checkpoint must **contain** the selected root; a document checkpoint can supply just its
sidebar. Inspect the returned plan's operations, affected IDs, before/after hashes, dependency
resolution, discarded interaction state and conflicts. Do not apply a conflicting plan.
Apply the exact request from that preview and its `planHash`:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"restore.apply","request":{"eventId":"restore-1","actorId":"producer","checkpointId":"C1","scopeId":"sidebar","expectedRevision":"CURRENT_REVISION","expectedScopeHash":"HASH_FROM_SCOPE_INSPECT","statePolicy":"preserve-compatible","insertion":null},"planHash":"HASH_FROM_PREVIEW"}'
```

Restore replaces every authored descendant and ordering in that scope, preserves its current
parent/slot and leaves current siblings intact. A deleted root needs an explicit existing
`insertion:{"parentId":"parent","beforeId":null}` (or an existing sibling anchor). Its missing
scope hash comes from `scope.inspect`; ancestors are never resurrected implicitly. Moved-out
descendants/ID collisions require a scope decision or cancellation, never stealing identities.
Inherited ancestor profiles/tokens/providers/action context are captured too. A changed outside
profile blocks restore unless the captured root explicitly isolates that profile itself.
Changed shared tokens/providers/actions, missing referenced nodes/resources or concurrent
edits block apply. Re-preview after resolving a conflict; do not silently broaden the scope.

Default `preserve-compatible` keeps current dirty controls, caret/focus and scroll locally.
Checkpoint `capture:null` stores no interaction values. Explicit `capture:"supported"` captures
only controls authored with `captureValue:true`, using supported version-1 scalar serializers:
text/search/editor, toggle/checkbox, slider/stepper and picker/popup (including their aliases).
Secure controls, `private:true`, unknown serializers and opaque browser state are excluded.
Capture refuses when the applied DOM revision is behind the checkpoint, including IME deferral.
Only explicit `statePolicy:"restore-captured"` applies historical captured values. Compatible
captured values can recover after process loss; uncaptured typing/caret/browser state cannot.
Restores never invoke control actions or send anything to agents.

Every successful restore appends a revision with source-checkpoint provenance. Newer captures
remain inspectable/restorable; this provides no back/forward or fork UI. Retry ambiguous writes
with their original event ID and command, even after later edits or restart. Known retries
return the original acknowledgment before stale/preview checks. An uncommitted restore needs
a fresh explicit preview after restart. Read-only historical versions require export or an
explicit future migration; never substitute the installed kit for their pinned bytes.
