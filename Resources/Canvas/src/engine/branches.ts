import { z } from 'zod';
import { historyRequestSchema } from './protocol.ts';
import type { BranchRecord, DocumentState, HistoryRequest, Json } from './protocol.ts';
import type { EventEnvelope } from './events.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
import type { RestorePreview } from './restore.ts';
import { restorePreviewSchema, planRestore, applyRestore, currentScopeHash, releasableIds } from './restore.ts';
import type { RollbackRetention } from './restore.ts';
import type { DependencyEnvironment } from './dependencies.ts';
import { danglingReferences } from './dependencies.ts';
import { descendants, fail, validateDocument } from './model.ts';
import { hashJson, hashJsonTrusted, hashScope } from './hash.ts';

const id = z.string().min(1), hash = z.string().regex(/^[a-f0-9]{64}$/);
export const historyPlanSchema = z.strictObject({ request: historyRequestSchema, sourceCheckpointId: id,
  cursorId: id.nullable(), restore: restorePreviewSchema.nullable(), beforeHash: hash, afterHash: hash,
  // The IDs a scope removal (no source restore) frees; absent on plans recorded before rollbacks freed IDs, which tombstone them all.
  released: z.array(id).optional(),
  conflicts: z.array(z.strictObject({ code: z.enum(['stale', 'identity', 'ownership', 'dependency', 'missing-parent']), nodeIds: z.array(id), explanation: z.string() })), planHash: hash });
export type HistoryPlan = z.infer<typeof historyPlanSchema>;
export type HistoryEntry = { id: string; checkpointId: string; scopeId: string; previousEntryId: string | null;
  synthetic?: boolean; branchId: string; revision: string; checkpointScopeId: string; label: string; parentCheckpointId: string | null; treeHash: string; };
export const entryId = (checkpointId: string, scopeId: string) => hashJsonTrusted({ checkpointId, scopeId });
export function forkRecord(state: DocumentState, eventId: string, sourceCheckpointId: string | null, label: string): BranchRecord {
  return { id: `branch-${hashJson({ eventId }).slice(0, 24)}`, parentBranchId: state.branchId,
    forkRevision: state.revision, sourceCheckpointId, label };
}
export function bindEditRevision(authoredRevision: string, fork: BranchRecord | undefined, scopedEdits: { scopeId: string; previousEntryId: string | null; treeHash: string }[] | undefined, version: 1 | 2 = 1) {
  const lineage = { fork: fork ?? null, scopedEdits: scopedEdits ?? [] };
  return hashJson({ authoredRevision, lineage: version === 1 ? lineage : { version, ...lineage } });
}
export function forkRevision(state: DocumentState, branch: BranchRecord) { return hashJson({ parent: state.revision, branch }); }

type BranchTip = { id: string; tipRevision: string; label: string; parentBranchId: string | null; forkRevision: string | null; sourceCheckpointId: string | null };
// Checkpoint grouping never enters this graph. Cursors name checkpoints/retained edits;
// restore event IDs remain a separate chronological provenance/undo chain.
//
// The projection is incremental: `apply` folds one validated event in, so a long journal is walked once per process,
// not once per command. `fork` is the cheap copy a candidate event is validated against before it is committed.
export class HistoryProjector {
  entries = new Map<string, HistoryEntry>(); cursors = new Map<string, string | null>();
  branches = new Map<string, BranchTip>();
  provenance = new Map<string, { checkpointId: string; eventId: string; branchId: string; sourceBranchId: string }>();
  undos = new Map<string, EventEnvelope>();
  // A sibling can consume the document fork without editing this restored scope.
  // Keep its next logical edit pending until that scope is edited or checkpointed.
  pendingScopeEdits = new Set<string>();
  needsFork = false;
  private branchId: string;
  private initial: DocumentState;
  private checkpoints: Map<string, HydratedCheckpoint>;
  constructor(initial: DocumentState, checkpoints: Map<string, HydratedCheckpoint>) {
    this.initial = initial; this.checkpoints = checkpoints; this.branchId = initial.branchId;
    this.branches.set(initial.branchId, { id: initial.branchId, tipRevision: initial.revision, label: initial.branchId, parentBranchId: null, forkRevision: null, sourceCheckpointId: null });
  }
  fork(checkpoints = this.checkpoints) {
    const next = new HistoryProjector(this.initial, checkpoints);
    next.entries = new Map(this.entries); next.cursors = new Map(this.cursors);
    next.branches = new Map([...this.branches].map(([key, value]) => [key, { ...value }]));
    next.provenance = new Map(this.provenance); next.undos = new Map(this.undos); next.pendingScopeEdits = new Set(this.pendingScopeEdits);
    next.needsFork = this.needsFork; next.branchId = this.branchId;
    return next;
  }
  private addBranch(b: BranchRecord, revision: string) {
    if (this.branches.has(b.id) || b.parentBranchId !== this.branchId) fail('branch', 'branch identity reused or parent differs');
    this.branches.set(b.id, { ...b, tipRevision: revision }); this.branchId = b.id;
  }
  apply(event: EventEnvelope) {
    const { entries, cursors, branches, provenance, undos, pendingScopeEdits, initial, checkpoints } = this;
    if (event.kind === 'checkpoint.created') {
      const c = checkpoints.get(event.payload.id)!;
      // The scopes come from the checkpoint's own record, so a checkpoint whose blobs are not loaded yet (CheckpointHydrator) can be folded in; its
      // tree hashes are read when an entry's `treeHash` is, which is when the checkpoint has to be loaded anyway.
      for (const scopeId of Object.keys(c.checkpoint.nodes)) {
        const cursor = cursors.get(scopeId), old = cursor ? entries.get(cursor) : undefined;
        const id = old?.synthetic && old.revision === c.checkpoint.revision ? old.id : entryId(c.checkpoint.id, scopeId);
        const entry: HistoryEntry = { id, checkpointId: c.checkpoint.id, scopeId, previousEntryId: old?.id === id ? old.previousEntryId : cursors.get(scopeId) ?? null,
          branchId: c.checkpoint.branchId, revision: c.checkpoint.revision, checkpointScopeId: c.checkpoint.scopeId, label: c.checkpoint.label,
          parentCheckpointId: c.checkpoint.parentCheckpointId, get treeHash() {
            const value = c.treeHashes?.get(scopeId) ?? hashScope({ ...initial, rootId: c.checkpoint.scopeId, nodes: c.nodes }, scopeId);
            Object.defineProperty(entry, 'treeHash', { value, enumerable: true, writable: true, configurable: true }); return value;
          } };
        entries.set(id, entry);
        cursors.set(scopeId, id); pendingScopeEdits.delete(scopeId);
      }
    }
    if (event.kind === 'mutation') {
      if (event.fork) this.addBranch(event.fork, event.revision);
      branches.get(this.branchId)!.tipRevision = event.revision;
      for (const edit of event.scopedEdits ?? []) {
        const id = hashJson({ eventId: event.eventId, scopeId: edit.scopeId });
        entries.set(id, { id, checkpointId: `revision:${event.revision}`, scopeId: edit.scopeId, previousEntryId: edit.previousEntryId, treeHash: edit.treeHash,
          synthetic: true, branchId: this.branchId, revision: event.revision, checkpointScopeId: edit.scopeId, label: `Edit ${event.eventId}`, parentCheckpointId: null });
        cursors.set(edit.scopeId, id); pendingScopeEdits.delete(edit.scopeId);
      }
      this.needsFork = false;
    }
    if (event.kind === 'branch.forked') { this.addBranch(event.payload, event.revision); this.needsFork = false; }
    if (event.kind === 'restore.applied' || event.kind === 'history.applied') {
      const meta = event.kind === 'restore.applied' ? event.payload.lineage : event.payload;
      const checkpointId = event.payload.sourceCheckpointId;
      if (meta) {
        this.addBranch(meta.branch, event.revision);
        pendingScopeEdits.add(event.scopeId);
        cursors.set(event.scopeId, event.kind === 'history.applied' ? event.payload.plan.cursorId : [...entries.values()].find(e => e.checkpointId === checkpointId && e.scopeId === event.scopeId)?.id ?? null);
        const source = checkpoints.get(checkpointId);
        if (source && Object.hasOwn(source.nodes, event.scopeId)) {
          const selected = descendants({ ...initial, rootId: source.checkpoint.scopeId, nodes: source.nodes }, event.scopeId);
          for (const scope of selected) {
            pendingScopeEdits.add(scope);
            if (scope === event.scopeId) continue;
            const entry = [...entries.values()].find(e => e.scopeId === scope && e.checkpointId === checkpointId);
            if (entry) cursors.set(scope, entry.id);
          }
        }
        undos.set(event.scopeId, event);
      }
      const source = checkpoints.get(checkpointId);
      if (source && Object.hasOwn(source.nodes, event.scopeId)) {
        const replaced = descendants({ ...initial, rootId: source.checkpoint.scopeId, nodes: source.nodes }, event.scopeId);
        for (const scope of replaced) provenance.delete(scope);
      }
      provenance.set(event.scopeId, { checkpointId, eventId: event.eventId, branchId: this.branchId, sourceBranchId: source?.checkpoint.branchId ?? event.branchId });
      this.needsFork = true;
    }
  }
}
export function projectHistory(initial: DocumentState, events: EventEnvelope[], checkpoints: Map<string, HydratedCheckpoint>) {
  const projector = new HistoryProjector(initial, checkpoints);
  for (const event of events) projector.apply(event);
  return projector;
}
export type HistoryProjection = HistoryProjector;
export function historyView(state: DocumentState, projection: HistoryProjection, scopeId: string) {
  const entries = [...projection.entries.values()].filter(e => e.scopeId === scopeId);
  const cursorId = projection.cursors.get(scopeId) ?? null, cursor = cursorId ? projection.entries.get(cursorId) : undefined;
  const dirty = !!cursor && cursor.treeHash !== currentScopeHash(state, scopeId);
  const backId = dirty ? cursorId : cursor?.previousEntryId ?? null;
  return { scopeId, revision: state.revision, branchId: state.branchId, deleted: !Object.hasOwn(state.nodes, scopeId), cursorId, dirty,
    entries, back: backId ? projection.entries.get(backId) ?? null : null,
    forward: entries.filter(e => e.previousEntryId === cursorId),
    undoEventId: projection.undos.get(scopeId)?.eventId ?? null, branches: [...projection.branches.values()],
    provenance: [...projection.provenance].map(([scopeId, source]) => ({ scopeId, ...source })),
    mixedProvenance: projection.provenance.size > 0 && (!projection.provenance.has(state.rootId) || new Set([...projection.provenance.values()].map(p => p.checkpointId)).size > 1) };
}
export function selectHistoryTarget(state: DocumentState, projection: HistoryProjection, request: HistoryRequest) {
  if (request.expectedRevision !== state.revision) fail('stale', 'history revision changed; refresh comparison');
  const view = historyView(state, projection, request.scopeId);
  let entry: HistoryEntry | undefined;
  if (request.direction === 'back') {
    entry = view.back ?? undefined;
    if (request.targetId && entry?.id !== request.targetId && entry?.checkpointId !== request.targetId) fail('lineage-required', 'Back target no longer matches the selected lineage');
  }
  if (request.direction === 'forward') {
    if (view.forward.length > 1 && !request.targetId) fail('lineage-required', 'Forward has multiple lineages; explicitly select one');
    entry = request.targetId ? view.forward.find(e => e.id === request.targetId || e.checkpointId === request.targetId) : view.forward[0];
  }
  if (request.direction === 'select') entry = view.entries.find(e => e.id === request.targetId || e.checkpointId === request.targetId);
  if (!entry) fail('history', 'no checkpoint on the selected lineage');
  return entry;
}
export function scopedEditEntries(before: DocumentState, after: DocumentState, projection: HistoryProjection, version: 1 | 2 = 2) {
  return [...projection.cursors].sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0).flatMap(([scopeId, previousEntryId]) => {
    const cursor = previousEntryId ? projection.entries.get(previousEntryId) : undefined;
    const treeHash = currentScopeHash(after, scopeId);
    return (projection.needsFork || cursor?.synthetic || version === 2 && projection.pendingScopeEdits.has(scopeId)) && treeHash !== currentScopeHash(before, scopeId) ? [{ scopeId, previousEntryId, treeHash }] : [];
  });
}
export function sealHistoryPlan(plan: Omit<HistoryPlan, 'planHash'>): HistoryPlan { return { ...plan, planHash: hashJson(plan as unknown as Json) }; }
export function planHistory(state: DocumentState, source: HydratedCheckpoint, request: HistoryRequest, cursorId: string | null, environment: DependencyEnvironment,
  restore?: RestorePreview, retention?: RollbackRetention): HistoryPlan {
  const beforeHash = currentScopeHash(state, request.scopeId);
  if (Object.hasOwn(source.nodes, request.scopeId)) {
    const plan = restore ?? planRestore(state, source, { eventId: request.eventId, actorId: request.actorId, checkpointId: source.checkpoint.id,
      scopeId: request.scopeId, expectedRevision: request.expectedRevision, expectedScopeHash: beforeHash, statePolicy: request.statePolicy, insertion: request.insertion }, environment, [], 2, retention);
    return sealHistoryPlan({ request, sourceCheckpointId: source.checkpoint.id, cursorId, restore: restorePreviewSchema.parse(plan), beforeHash, afterHash: plan.afterHash, conflicts: plan.conflicts });
  }
  const conflicts: HistoryPlan['conflicts'] = [];
  if (source.checkpoint.documentId !== state.documentId || source.checkpoint.scopeId !== state.rootId) conflicts.push({ code: 'identity', nodeIds: [request.scopeId], explanation: 'source checkpoint does not contain this scope' });
  if (request.expectedRevision !== state.revision) conflicts.push({ code: 'stale', nodeIds: [request.scopeId], explanation: 'history revision changed; refresh comparison' });
  if (request.scopeId === state.rootId || !Object.hasOwn(state.nodes, request.scopeId)) conflicts.push({ code: 'identity', nodeIds: [request.scopeId], explanation: 'removing a retained scope requires a surviving non-document root' });
  const released = retention && Object.hasOwn(state.nodes, request.scopeId) ? releasableIds(state, request.scopeId, descendants(state, request.scopeId), new Set(), retention) : undefined;
  if (!conflicts.length) conflicts.push(...danglingReferences(removeScope(state, request.scopeId, released)));
  return sealHistoryPlan({ request, sourceCheckpointId: source.checkpoint.id, cursorId, restore: null, beforeHash, afterHash: hashJson(null), conflicts, ...(released ? { released } : {}) });
}
function removeScope(state: DocumentState, scopeId: string, released?: readonly string[]) {
  const next = structuredClone(state), ids = descendants(state, scopeId), freed = new Set(released);
  for (const node of Object.values(next.nodes)) node.children = node.children.filter(id => id !== scopeId);
  for (const id of ids) { delete next.nodes[id]; if (!freed.has(id)) next.tombstones.push(id); }
  next.tombstones = [...new Set(next.tombstones.filter(id => !freed.has(id)))].sort(); validateDocument(next); return next;
}
export function applyHistory(state: DocumentState, source: HydratedCheckpoint, plan: HistoryPlan) {
  if (plan.conflicts.length) fail('restore-conflict', JSON.stringify(plan.conflicts));
  if (plan.request.expectedRevision !== state.revision || plan.beforeHash !== currentScopeHash(state, plan.request.scopeId)) fail('stale', 'history comparison changed; refresh');
  const next = plan.restore ? applyRestore(state, source, plan.restore) : removeScope(state, plan.request.scopeId, plan.released);
  next.revision = hashJson({ parent: state.revision, history: plan.request, planHash: plan.planHash, treeHash: hashScope(next, next.rootId), tombstones: next.tombstones });
  return next;
}
