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
A rollback frees the IDs it removes: a restore, history select, undo or branch adoption leaves a node
that was added after the checkpoint untombstoned, so a retry may add the same ID again (restore to the base
checkpoint, then stream the corrected delta). An explicit `remove`/`del` still retires its ID for good, and a
removed ID stays refused while a durable record names it: a checkpoint you created, an annotation anchor (or its
ancestry), or a sent comment's selection or threads. A restore of the whole document also frees IDs the
abandoned span deleted; a scoped restore frees the IDs it removes plus the span-deleted IDs that were inside that scope
when deleted. IDs deleted outside the scope or before the checkpoint stay refused.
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
remain inspectable/restorable. The persistent History panel supplies scope selection,
checkpoint groups, Back/Forward, Undo restore, branch comparison/fork, and explicit Apply. Retry ambiguous writes
with their original event ID and command, even after later edits or restart. Known retries
return the original acknowledgment before stale/preview checks. An uncommitted restore needs
a fresh explicit preview after restart. Read-only historical versions require export or an
explicit future migration; never substitute the installed kit for their pinned bytes.


## Scoped history and branches

Open the canvas and use History. Select a scope (including retained deleted scopes), or turn
on Pick scope and click an element. Picking suppresses the control action; its revision names
the actual rendered DOM, including while IME delays a committed update. The shared element
mapping/rectangle channel contains no native authority. Choose a checkpoint or Back/Forward
for a read-only authored Before/After comparison. Private live values/caret remain mounted;
Leave comparison returns to them. Apply comparison is the only authored publication. The
panel shows source/group labels, conflict/reset/dependency reasons and mixed provenance.
Changing policy, insertion parent/anchor, scope or a selected target invalidates the old
Apply; refresh/review before a separate Apply. An authored change also disables the old Apply; Refresh comparison requires separate review and
Apply. Deleted scopes require an explicitly chosen existing insertion parent and anchor (or
append after choosing the parent). No missing ancestor is resurrected.

The CLI uses the existing bounded, authorized opaque route for every semantic command, including
queries; it does not open a weaker read-only mutation route. Native raw read/export still work
while Canvas is disabled. Obtain the current revision/branch and explicit forward choices:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"history.list","scopeId":"sidebar"}'
flightdeck canvas apply CANVAS_ID '{"kind":"history.preview","request":{"eventId":"back-1","actorId":"producer","scopeId":"sidebar","direction":"back","targetId":null,"expectedRevision":"CURRENT_REVISION","statePolicy":"preserve-compatible","insertion":null}}'
```

Preview returns `plan` and an authored `comparison` with before/after documents. Inspect
`plan.conflicts`, hashes, `restore.operations`, dependency resolution and discarded state.
Use that exact request and returned `plan.planHash` for Apply:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"history.apply","request":{"eventId":"back-1","actorId":"producer","scopeId":"sidebar","direction":"back","targetId":null,"expectedRevision":"CURRENT_REVISION","statePolicy":"preserve-compatible","insertion":null},"planHash":"PLAN_HASH"}'
```

Directions all use the same two-phase preview/apply protocol:

- `back`: null target follows the logical predecessor (dirty uncheckpointed work first returns
  to its checkpoint); `forward`: choose an entry `id` from `history.list.forward` when there
  are multiple lineages. Ambiguity refuses; no implicit branch choice.
- `select`: target a checkpoint ID or history entry ID. A document checkpoint can supply just
  the selected sidebar/element. Retained edits use their returned entry ID.
- `undo`: null targets the latest restore for this scope; an explicit target must equal
  `undoEventId`. This restores its authored before-image and keeps current siblings. Undo of
  a deleted-root resurrection removes that subtree again. Before-images omit private state;
  use `preserve-compatible` unless a source explicitly captured supported state.
- `branch`: target an explicit `history.list.branches[].id` to compare/adopt only the selected
  scope from that retained tip. This is selective adoption, with no automatic merge.

Fork the current authored state explicitly:

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"branch.fork","eventId":"fork-1","actorId":"producer","branchId":"sidebar-experiment","label":"Sidebar experiment","expectedRevision":"CURRENT_REVISION"}'
```

Historic restores and the first edit after a restore create new branches with fork/source
provenance. Original tips and checkpoint manifests remain immutable. Edits from old history
are forward choices even before another named checkpoint; a later checkpoint labels that same
logical position. Checkpoint containment, document revision ancestry, logical scoped previous
pointers, and chronological restore-event provenance are separate. Undo does not make Back and
Forward toggle between restore audit events.

Comparisons retain at most 64 ephemeral history tokens (and 64 legacy restore tokens).
An evicted token explicitly reports stale/expired; refresh and review before a new Apply.
An authored revision, dependency, interaction reset or lineage change is checked again inside
serialized commit preparation. Restart discards uncommitted previews. Keep the original command
for retries after lost acknowledgments: recovery indexes original intent before fresh planning,
then native permission/lease checks and deduplication precede stale-sequence checks. A genuinely
new comparison needs a new event ID. Replay/Undo/branch adoption never execute control actions
or agent deliveries. Exact unavailable historical kit versions remain read-only/exportable.

History's own undo copies (`history-…` IDs) are internal: preview, inspect, export, snapshot and restore refuse them with
`checkpoint_internal`. Name a checkpoint you created.
