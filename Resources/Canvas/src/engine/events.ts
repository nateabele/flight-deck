import { z } from 'zod';
import { commandSchema, feedbackSchema, checkpointSchema, resourceSchema, actionSchema, ENGINE_VERSION, checkpointCommandSchema, restoreCommandSchema } from './protocol.ts';
import type { Command, DocumentState, DocumentRevision } from './protocol.ts';
import { reduce } from './reduce.ts';
import { fail, validateDocument } from './model.ts';
import { hashScope, hashJson } from './hash.ts';
import { checkpointRecordSchema } from './checkpoints.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
import { restorePreviewSchema, planRestore, applyRestore } from './restore.ts';
import { captureDependencies, dependencyHash, registerDependency } from './dependencies.ts';
import type { Resource, Action, Json, InteractionSnapshot } from './protocol.ts';
import { validateKitManifest } from '../kit/resources.ts';
import { canonicalType } from '../kit/catalog.ts';
import { compatibleValue, constraintsFor } from '../kit/constraints.ts';
import { captureIdentity, supportsCapture } from './checkpoints.ts';
const id = z.string().min(1);
const common = {
  schemaVersion: z.literal(1), canvasId: id, documentId: id, sessionId: id,
  eventId: id, actorId: id, scopeId: id, branchId: id, baseRevision: id,
  revision: id, transactionId: id,
};
const variants = [
  z.strictObject({ ...common, kind: z.literal('mutation'), payload: commandSchema }),
  z.strictObject({ ...common, kind: z.literal('feedback'), payload: feedbackSchema }),
  z.strictObject({ ...common, kind: z.literal('checkpoint'), payload: checkpointSchema }),
  z.strictObject({ ...common, kind: z.literal('resource'), payload: resourceSchema }),
  z.strictObject({ ...common, kind: z.literal('action'), payload: actionSchema }),
  z.strictObject({ ...common, kind: z.literal('diagnostic'), payload: z.strictObject({ code: id, explanation: z.string() }) }),
  z.strictObject({ ...common, kind: z.literal('checkpoint.created'), originalIntent: checkpointCommandSchema, payload: checkpointRecordSchema }),
  z.strictObject({ ...common, kind: z.literal('restore.applied'), originalIntent: restoreCommandSchema,
    payload: z.strictObject({ plan: restorePreviewSchema, sourceCheckpointId: id, previousEntryId: id.nullable() }) }),
] as const;
export const pendingEventSchema = z.discriminatedUnion('kind', variants);
const sequence = z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
export const eventEnvelopeSchema = z.discriminatedUnion('kind', [
  variants[0].extend({ seq: sequence }),
  variants[1].extend({ seq: sequence }),
  variants[2].extend({ seq: sequence }),
  variants[3].extend({ seq: sequence }),
  variants[4].extend({ seq: sequence }),
  variants[5].extend({ seq: sequence }),
  variants[6].extend({ seq: sequence }),
  variants[7].extend({ seq: sequence }),
]);
// Pending records omit the storage-assigned sequence; committed records require it.
export type PendingEnvelope = z.infer<typeof pendingEventSchema>;
export type EventEnvelope = PendingEnvelope & { seq: number };
export function decodeEvent(value: unknown): EventEnvelope {
  return eventEnvelopeSchema.parse(value);
}
export function prepareMutation(state: DocumentState, command: Command, identity: { canvasId: string; sessionId: string }): PendingEnvelope {
  const candidate = reduce(state, command);
  return pendingEventSchema.parse({ schemaVersion: 1, ...identity, documentId: state.documentId,
    eventId: command.eventId, actorId: command.actorId, kind: 'mutation', scopeId: command.scopeId,
    branchId: command.branchId, baseRevision: command.baseRevision, revision: candidate.revision,
    transactionId: command.transactionId, payload: command });
}
export function replay(initial: DocumentState, input: unknown[], throughSeq = 0, identity?: { canvasId: string; sessionId: string }, checkpoints = new Map<string, HydratedCheckpoint>(), observe?: (state: DocumentState, event: EventEnvelope) => void) {
  validateDocument(initial);
  let state = initial, lastSeq = throughSeq;
  let origin = identity;
  const seen = new Set<string>();
  const revisions: DocumentRevision[] = [];
  const events: EventEnvelope[] = [];
  const resources = new Map<string, Resource>(), actions = new Map<string, Action>(), seenCheckpoints = new Map<string, HydratedCheckpoint>(), scopedHeads = new Map<string, string>();
  const registered = new Map<string, Resource | Action>();
  const captured = new Map<string, { revision: string; control: InteractionSnapshot['controls'][number] }>();
  const retainCompatibleCaptures = (next: DocumentState, restoring: boolean) => {
    for (const [id, saved] of captured) {
      const node = Object.hasOwn(next.nodes, id) ? next.nodes[id] : undefined, previous = Object.hasOwn(state.nodes, id) ? state.nodes[id] : undefined, value = saved.control.value;
      const type = node ? canonicalType(node.type) : '';
      // A deletion discards the saved state permanently. Later resurrection of that ID
      // needs another explicit captured restore; a default restore cannot revive it.
      const reset = !restoring && previous && node && ['valueReset', 'value', 'checked', 'selected', 'open', 'expanded'].some(key => hashJson(previous.props[key] ?? null) !== hashJson(node.props[key] ?? null));
      if (!node || !previous || !supportsCapture(node) || saved.control.identity !== captureIdentity(node) || reset ||
          typeof value === 'string' && (!compatibleValue(value, constraintsFor(node, type)) || ['Picker', 'PopUpButton'].includes(type) && !node.children.some(child => String(next.nodes[child].props.value ?? '') === value))) captured.delete(id);
    }
  };
  const rememberCapture = (snapshot: InteractionSnapshot | null) => {
    for (const control of snapshot?.controls ?? []) captured.set(control.nodeId, { revision: snapshot!.revision, control });
  };
  for (const raw of input) {
    const event = decodeEvent(raw);
    origin ??= { canvasId: event.canvasId, sessionId: event.sessionId };
    if (event.canvasId !== origin.canvasId || event.sessionId !== origin.sessionId || event.documentId !== state.documentId) fail('identity', 'foreign replay event');
    if (event.seq !== lastSeq + 1) fail('sequence', 'journal must be contiguous');
    if (seen.has(event.eventId)) fail('identity', 'duplicate journal event ID');
    if (event.branchId !== state.branchId || event.baseRevision !== state.revision) fail('stale', 'event base differs');
    if (event.kind === 'mutation') {
      const c = event.payload;
      if (c.eventId !== event.eventId || c.actorId !== event.actorId || c.scopeId !== event.scopeId || c.branchId !== event.branchId || c.baseRevision !== event.baseRevision || c.transactionId !== event.transactionId) fail('identity', 'command/envelope mismatch');
      const next = reduce(state, c);
      if (next.revision !== event.revision) fail('hash', 'derived revision differs');
      revisions.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: null, treeHash: hashScope(next, next.rootId) });
      retainCompatibleCaptures(next, false); state = next;
    } else if (event.kind === 'restore.applied') {
      const intent = event.originalIntent, request = intent.request, c = seenCheckpoints.get(request.checkpointId);
      if (!c || request.eventId !== event.eventId || request.actorId !== event.actorId || request.scopeId !== event.scopeId || event.transactionId !== event.eventId || event.payload.sourceCheckpointId !== c.checkpoint.id || event.payload.previousEntryId !== (scopedHeads.get(request.scopeId) ?? null)) fail('identity', 'restore intent/provenance mismatch');
      const pinnedKit = event.payload.plan.dependencyResolution.kit;
      const plan = planRestore(state, c, request, { resources: [...resources.values()], actions: [...actions.values()], kit: pinnedKit ? validateKitManifest(pinnedKit, 'retained') : null }, event.payload.plan.discardedState, event.payload.plan.dependencyResolution.schemaVersion);
      if (intent.planHash !== plan.planHash || hashJson(plan as unknown as Json) !== hashJson(event.payload.plan as unknown as Json)) fail('hash', 'restore plan differs');
      const next = applyRestore(state, c, plan);
      if (event.revision !== next.revision) fail('hash', 'restore revision differs');
      revisions.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: c.checkpoint.id, treeHash: hashScope(next, next.rootId) });
      retainCompatibleCaptures(next, true); rememberCapture(plan.interaction);
      scopedHeads.set(request.scopeId, event.eventId); state = next;
    } else {
      if (event.revision !== state.revision) fail('revision', 'non-design event changed design revision');
      if (event.kind === 'resource') { registerDependency(registered, event.payload); resources.set(event.payload.resourceId, event.payload); }
      if (event.kind === 'action') { registerDependency(registered, event.payload); actions.set(event.payload.actionId, event.payload); }
      if (event.kind === 'checkpoint.created') {
        const c = event.payload, intent = event.originalIntent, hydrated = checkpoints.get(c.id);
        if (!hydrated || seenCheckpoints.has(c.id) || hashJson(hydrated.checkpoint) !== hashJson(c) || c.seq !== event.seq || c.revision !== state.revision || c.documentId !== state.documentId || c.branchId !== state.branchId || c.scopeId !== event.scopeId || intent.eventId !== event.eventId || intent.actorId !== event.actorId || intent.expectedRevision !== state.revision || intent.scopeId !== c.scopeId || intent.checkpointId !== c.id || intent.label !== c.label || intent.parentCheckpointId !== c.parentCheckpointId || event.transactionId !== event.eventId || (!!intent.capture !== !!hydrated.interaction)) fail('identity', 'checkpoint intent/record mismatch');
        if (c.parentCheckpointId) {
          const parent = seenCheckpoints.get(c.parentCheckpointId);
          if (!parent || parent.checkpoint.scopeId === c.scopeId || !Object.hasOwn(parent.nodes, c.scopeId)) fail('identity', 'checkpoint grouping parent is not a containing ancestor');
        }
        if (hashScope(state, c.scopeId) !== c.treeHash) fail('hash', 'checkpoint differs from authored subtree');
        const deps = captureDependencies(state, c.scopeId, { resources: [...resources.values()], actions: [...actions.values()], kit: null }, false, undefined, hydrated.dependencies.schemaVersion); deps.kit = hydrated.dependencies.kit;
        if (dependencyHash(deps) !== c.dependencyHash) fail('hash', 'checkpoint dependencies differ');
        seenCheckpoints.set(c.id, hydrated);
        rememberCapture(hydrated.interaction);
      }
    }
    seen.add(event.eventId); events.push(event); lastSeq = event.seq;
    observe?.(state, event);
  }
  const captureGroups = new Map<string, InteractionSnapshot>();
  for (const saved of captured.values()) {
    const group = captureGroups.get(saved.revision) ?? { schemaVersion: 1, revision: saved.revision, controls: [] };
    group.controls.push(saved.control); captureGroups.set(saved.revision, group);
  }
  return { state, lastSeq, revisions, events, engineVersion: ENGINE_VERSION, capturedInteractions: [...captureGroups.values()] };
}
