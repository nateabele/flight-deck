import { z } from 'zod';
import { restoreRequestSchema, restorePlanSchema, interactionSnapshotSchema } from './protocol.ts';
import type { DocumentState, RestoreRequest, RestorePlan, Conflict, Operation, InteractionSnapshot } from './protocol.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
import { captureIdentity } from './checkpoints.ts';
import { compareDependencies, captureDependencies, dependencyHash, dependencySnapshotSchema, inheritedContext, compareInheritedContext, withNodeContext, danglingReferences } from './dependencies.ts';
import type { DependencyEnvironment, DependencySnapshot } from './dependencies.ts';
import { descendants, fail, validateDocument } from './model.ts';
import { hashJson, hashScope } from './hash.ts';
import type { Json } from './protocol.ts';

export type RestorePreview = RestorePlan & { planHash: string; dependencyResolution: DependencySnapshot;
  discardedState: { nodeId: string; reason: string }[]; interaction: InteractionSnapshot | null; };
export const restorePreviewSchema = restorePlanSchema.extend({ planHash: z.string().regex(/^[a-f0-9]{64}$/),
  dependencyResolution: dependencySnapshotSchema, discardedState: z.array(z.strictObject({ nodeId: z.string(), reason: z.enum(['control/binding/serializer changed', 'removed', 'constraints changed: incompatible dirty value', 'selected option removed', 'captured value incompatible with constraints/options']) })), interaction: interactionSnapshotSchema.nullable() });
export function sealRestorePlan(plan: Omit<RestorePreview, 'planHash'> | RestorePreview): RestorePreview {
  const { planHash: _, ...body } = plan as RestorePreview;
  return { ...body, planHash: hashJson(body as unknown as Json) };
}
/**
 * What a rollback leaves tombstoned. `referenced` is every node ID a durable record still names (see `Replayer.rollbackRetention`);
 * `baseTombstones` is the document's tombstones at the restored checkpoint, or null when that state is unavailable;
 * `deletedWithin` says which of the given tombstoned IDs were inside `scopeId` when the journal deleted them (the removing event's pre-state
 * ancestry). An ID whose location the journal cannot establish is not in the answer.
 */
export type RollbackRetention = { referenced: ReadonlySet<string>; baseTombstones: readonly string[] | null; deletedWithin: (scopeId: string, ids: readonly string[]) => ReadonlySet<string> };
/**
 * The IDs a rollback frees: those it removes, and the ones the abandoned span (everything after the checkpoint) deleted: all of them for a restore of the
 * whole document, and for a scoped restore only those that were inside the scope when they were deleted (an explicit delete outside a rollback still
 * retires its ID for good). IDs tombstoned before the checkpoint stay tombstoned, and so does whatever a durable record still names.
 */
export function releasableIds(state: DocumentState, scopeId: string, removed: Iterable<string>, restored: ReadonlySet<string>, retention: RollbackRetention): string[] {
  const ids = new Set(removed);
  if (retention.baseTombstones) {
    const base = new Set(retention.baseTombstones), later = state.tombstones.filter(id => !base.has(id) && !restored.has(id) && !retention.referenced.has(id));
    for (const id of scopeId === state.rootId ? later : later.length ? retention.deletedWithin(scopeId, later) : []) ids.add(id);
  }
  return [...ids].filter(id => !restored.has(id) && !retention.referenced.has(id)).sort();
}
export function currentScopeHash(state: DocumentState, id: string): string { return Object.hasOwn(state.nodes, id) ? hashScope(state, id) : hashJson(null); }
function checkpointState(c: HydratedCheckpoint): DocumentState { return { documentId: c.checkpoint.documentId, revision: c.checkpoint.revision, branchId: c.checkpoint.branchId, rootId: c.checkpoint.scopeId, nodes: c.nodes, tombstones: [] }; }
export function planRestore(state: DocumentState, checkpoint: HydratedCheckpoint, input: RestoreRequest, dependencies: DependencyEnvironment, reportedDiscards: RestorePreview['discardedState'] = [], replayVersion: 1 | 2 = 2, retention?: RollbackRetention): RestorePreview {
  const request = restoreRequestSchema.parse(structuredClone(input));
  const conflicts: Conflict[] = [], operations: Operation[] = [], affectedIds: string[] = [], discardedState: RestorePreview['discardedState'] = [];
  const conflict = (code: Conflict['code'], nodeIds: string[], explanation: string) => conflicts.push({ code, nodeIds, explanation });
  const scope = request.scopeId, exists = Object.hasOwn(state.nodes, scope), beforeHash = currentScopeHash(state, scope);
  const c = checkpoint.checkpoint, source = checkpointState(checkpoint);
  if (request.expectedRevision !== state.revision || request.expectedScopeHash !== beforeHash) conflict('stale', [scope], 'authored revision or scope changed; preview again');
  if (request.checkpointId !== c.id || c.documentId !== state.documentId || !Object.hasOwn(checkpoint.nodes, scope)) conflict('identity', [scope], 'checkpoint must belong to this document and contain the selected root ID');
  const selected = Object.hasOwn(checkpoint.nodes, scope) ? descendants(source, scope) : new Set<string>();
  const owned = exists ? descendants(state, scope) : new Set<string>();
  const released = retention ? releasableIds(state, scope, owned, selected, retention) : undefined;
  for (const id of selected) if (Object.hasOwn(state.nodes, id) && !owned.has(id)) conflict('ownership', [id], 'checkpoint descendant moved outside this scope; expand scope, clone with new IDs, or cancel');
  if (!exists && !request.insertion) conflict('missing-parent', [scope], 'deleted root requires explicit insertion into an existing parent/slot');
  if (exists && request.insertion) conflict('identity', [scope], 'surviving root keeps its current parent/slot; insertion is only for a deleted root');
  if (request.insertion) {
    const { parentId, beforeId } = request.insertion;
    if (!Object.hasOwn(state.nodes, parentId) || owned.has(parentId) || selected.has(parentId)) conflict('missing-parent', [parentId], 'insertion parent is missing or inside the restored subtree; ancestors are never resurrected');
    else if (beforeId !== null && !state.nodes[parentId].children.includes(beforeId)) conflict('missing-parent', [beforeId], 'insertion anchor must belong to the current parent');
  }
  let resolution: DependencySnapshot = checkpoint.dependencies;
  if (selected.size) {
    const pinnedKit = checkpoint.dependencies.kit as DependencyEnvironment['kit'];
    // Scoped manifests retain reference identities, not copies of their external trees.
    // Existence is checked against the live candidate below, never the partial capture.
    resolution = captureDependencies(source, scope, { resources: checkpoint.dependencies.resources, actions: checkpoint.dependencies.actions, kit: null }, true, checkpoint.dependencies.inheritedContext, replayVersion);
    resolution.kit = pinnedKit;
    conflicts.push(...compareDependencies(resolution, dependencies, state, selected));
    if (exists) conflicts.push(...compareInheritedContext(resolution.inheritedContext, inheritedContext(state, scope, undefined, replayVersion), checkpoint.nodes[scope], replayVersion));
    else if (request.insertion && Object.hasOwn(state.nodes, request.insertion.parentId)) {
      const parentId = request.insertion.parentId;
      conflicts.push(...compareInheritedContext(resolution.inheritedContext, withNodeContext(inheritedContext(state, parentId, undefined, replayVersion), state.nodes[parentId], replayVersion), checkpoint.nodes[scope], replayVersion));
    }
  }
  if (replayVersion === 2 && selected.size && conflicts.every(c => c.code === 'dependency')) {
    // Validate both directions against the whole candidate. Outside nodes can refer to
    // newer descendants that this restore removes; checking captured outbound refs misses them.
    conflicts.push(...danglingReferences(replacementCandidate(state, checkpoint, request, released)));
  }
  if (request.statePolicy === 'restore-captured' && !checkpoint.interaction) conflict('dependency', [scope], 'no explicit supported interaction snapshot was captured');
  for (const id of new Set([...owned, ...selected])) {
    affectedIds.push(id);
    const old = Object.hasOwn(state.nodes, id) ? state.nodes[id] : undefined, restored = Object.hasOwn(checkpoint.nodes, id) ? checkpoint.nodes[id] : undefined;
    if (old && (!restored || captureIdentity(old) !== captureIdentity(restored))) discardedState.push({ nodeId: id, reason: restored ? 'control/binding/serializer changed' : 'removed' });
  }
  if (selected.size) {
    // This is a declarative atomic replacement plan. Historical IDs may be resurrected
    // only by this checkpoint-authorized path, never by ordinary insert commands.
    if (exists) {
      for (const id of state.nodes[scope].children) operations.push({ op: 'remove', nodeId: id });
      const old = state.nodes[scope], restored = checkpoint.nodes[scope];
      if (old.type !== restored.type) operations.push({ op: 'setType', nodeId: scope, type: restored.type });
      operations.push({ op: 'setProps', nodeId: scope, set: restored.props, unset: Object.keys(old.props).filter(key => !Object.hasOwn(restored.props, key)) });
    }
    const insert = (id: string, parentId: string, beforeId: string | null) => {
      const node = checkpoint.nodes[id]; operations.push({ op: 'insert', parentId, beforeId, node: { ...node, children: [] } });
      for (const child of node.children) insert(child, id, null);
    };
    if (!exists && request.insertion) insert(scope, request.insertion.parentId, request.insertion.beforeId);
    else if (exists) for (const child of checkpoint.nodes[scope].children) insert(child, scope, null);
  }
  for (const reset of reportedDiscards) {
    if (!affectedIds.includes(reset.nodeId)) fail('identity', 'interaction discard outside restored scope');
    if (!discardedState.some(r => r.nodeId === reset.nodeId && r.reason === reset.reason)) discardedState.push(reset);
  }
  discardedState.sort((a, b) => a.nodeId < b.nodeId ? -1 : a.nodeId > b.nodeId ? 1 : a.reason < b.reason ? -1 : a.reason > b.reason ? 1 : 0);
  const afterHash = selected.size ? hashScope(source, scope) : beforeHash;
  const base = { ...restorePlanSchema.parse({ request, conflicts, operations, beforeHash, afterHash, affectedIds: affectedIds.sort(), dependencyHash: dependencyHash(resolution), ...(released ? { released } : {}) }),
    dependencyResolution: resolution, discardedState, interaction: request.statePolicy === 'restore-captured' && checkpoint.interaction ? { ...checkpoint.interaction, controls: checkpoint.interaction.controls.filter(control => selected.has(control.nodeId)) } : null };
  return sealRestorePlan(base);
}
export function applyRestore(state: DocumentState, checkpoint: HydratedCheckpoint, plan: RestorePreview): DocumentState {
  if (plan.conflicts.length) fail('restore-conflict', JSON.stringify(plan.conflicts));
  if (state.revision !== plan.request.expectedRevision || currentScopeHash(state, plan.request.scopeId) !== plan.beforeHash) fail('stale', 'restore comparison changed');
  const scope = plan.request.scopeId, next = replacementCandidate(state, checkpoint, plan.request, plan.released);
  if (hashScope(next, scope) !== plan.afterHash) fail('hash', 'restore result differs from preview');
  next.revision = hashJson({ parent: state.revision, restore: plan.request as unknown as Json, planHash: plan.planHash, treeHash: hashScope(next, next.rootId), tombstones: next.tombstones });
  return next;
}
function replacementCandidate(state: DocumentState, checkpoint: HydratedCheckpoint, request: RestoreRequest, released?: readonly string[]): DocumentState {
  const scope = request.scopeId, source = checkpointState(checkpoint), restored = descendants(source, scope);
  const next = structuredClone(state), removed = Object.hasOwn(state.nodes, scope) ? descendants(state, scope) : new Set<string>();
  const freed = new Set(released);
  for (const id of removed) { delete next.nodes[id]; if (!restored.has(id)) next.tombstones.push(id); }
  for (const id of restored) Object.defineProperty(next.nodes, id, { value: structuredClone(checkpoint.nodes[id]), enumerable: true, configurable: true, writable: true });
  next.tombstones = [...new Set(next.tombstones.filter(id => !restored.has(id) && !freed.has(id)))].sort();
  if (!removed.size) {
    const { parentId, beforeId } = request.insertion!;
    const children = next.nodes[parentId].children;
    children.splice(beforeId === null ? children.length : children.indexOf(beforeId), 0, scope);
  }
  validateDocument(next);
  return next;
}
