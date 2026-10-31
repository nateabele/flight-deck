import { z } from 'zod';
import { commandSchema, feedbackSchema, checkpointSchema, resourceSchema, actionSchema, ENGINE_VERSION, checkpointCommandSchema, restoreCommandSchema, historyCommandSchema, forkCommandSchema, branchRecordSchema, annotationCommandSchema, annotationSchema, feedbackCommandSchema, deliverySchema } from './protocol.ts';
import type { Command, DocumentState, DocumentRevision } from './protocol.ts';
import { reduce } from './reduce.ts';
import { fail, validateDocument } from './model.ts';
import { hashScope, hashJson } from './hash.ts';
import { checkpointRecordSchema } from './checkpoints.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
import { restorePreviewSchema, planRestore, applyRestore, currentScopeHash } from './restore.ts';
import { captureDependencies, dependencyHash, registerDependency } from './dependencies.ts';
import type { Resource, Action, Json, InteractionSnapshot } from './protocol.ts';
import { validateKitManifest } from '../kit/resources.ts';
import { canonicalType } from '../kit/catalog.ts';
import { compatibleValue, constraintsFor } from '../kit/constraints.ts';
import { captureIdentity, supportsCapture } from './checkpoints.ts';
import { bindEditRevision, historyPlanSchema, projectHistory, forkRecord, forkRevision, selectHistoryTarget, planHistory, applyHistory, scopedEditEntries } from './branches.ts';
import { changeAnnotation } from './annotations.ts';
import type { Annotation } from './protocol.ts';
import { contextBytes, validateFrozenFeedback } from './feedback.ts';
import { hashBytes } from '../host/storage.ts';
const id = z.string().min(1);
const common = {
  schemaVersion: z.literal(1), canvasId: id, documentId: id, sessionId: id,
  eventId: id, actorId: id, scopeId: id, branchId: id, baseRevision: id,
  revision: id, transactionId: id,
};
const lineageSchema = z.strictObject({ branch: branchRecordSchema, before: checkpointRecordSchema, beforeCursorId: id.nullable(), revisionPolicy: z.literal('fork-bound-v1').optional() });
const variants = [
  z.strictObject({ ...common, kind: z.literal('mutation'), payload: commandSchema, fork: branchRecordSchema.optional(), lineageVersion: z.union([z.literal(1), z.literal(2)]).optional(), scopedEdits: z.array(z.strictObject({ scopeId: id, previousEntryId: id.nullable(), treeHash: z.string().regex(/^[a-f0-9]{64}$/) })).optional() }),
  z.strictObject({ ...common, kind: z.literal('feedback'), payload: feedbackSchema }),
  z.strictObject({ ...common, kind: z.literal('checkpoint'), payload: checkpointSchema }),
  z.strictObject({ ...common, kind: z.literal('resource'), payload: resourceSchema }),
  z.strictObject({ ...common, kind: z.literal('action'), payload: actionSchema }),
  z.strictObject({ ...common, kind: z.literal('diagnostic'), payload: z.strictObject({ code: id, explanation: z.string() }) }),
  z.strictObject({ ...common, kind: z.literal('checkpoint.created'), originalIntent: checkpointCommandSchema, payload: checkpointRecordSchema }),
  z.strictObject({ ...common, kind: z.literal('restore.applied'), originalIntent: restoreCommandSchema,
    payload: z.strictObject({ plan: restorePreviewSchema, sourceCheckpointId: id, previousEntryId: id.nullable(), lineage: lineageSchema.optional() }) }),
  z.strictObject({ ...common, kind: z.literal('history.applied'), originalIntent: historyCommandSchema,
    payload: lineageSchema.extend({ plan: historyPlanSchema, sourceCheckpointId: id, source: checkpointRecordSchema.nullable(), previousEntryId: id.nullable() }) }),
  z.strictObject({ ...common, kind: z.literal('branch.forked'), originalIntent: forkCommandSchema, payload: branchRecordSchema }),
  z.strictObject({ ...common, kind: z.literal('annotation.changed'), originalIntent: annotationCommandSchema, payload: annotationSchema }),
  z.strictObject({ ...common, kind: z.literal('feedback.sent'), originalIntent: feedbackCommandSchema, payload: deliverySchema }),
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
  variants[8].extend({ seq: sequence }),
  variants[9].extend({ seq: sequence }),
  variants[10].extend({ seq: sequence }),
  variants[11].extend({ seq: sequence }),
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
  const annotations = new Map<string, Annotation>();
  const annotationVersions = new Map<string, Set<string>>();
  const registered = new Map<string, Resource | Action>();
  const states = new Map<string, DocumentState>([[initial.revision, initial]]);
  const environment = (kit: unknown) => ({ resources: [...resources.values()], actions: [...actions.values()], kit: kit ? validateKitManifest(kit, 'retained') : null });
  const validateCapture = (record: z.infer<typeof checkpointRecordSchema>, at: DocumentState) => {
    const c = checkpoints.get(record.id);
    if (!c || seenCheckpoints.has(record.id) || hashJson(c.checkpoint) !== hashJson(record) || record.documentId !== at.documentId || record.revision !== at.revision || record.branchId !== at.branchId || record.scopeId !== at.rootId || hashScope(at, at.rootId) !== record.treeHash) fail('identity', 'history before/source capture differs');
    const deps = captureDependencies(at, at.rootId, environment(c.dependencies.kit), false, undefined, c.dependencies.schemaVersion);
    if (dependencyHash(deps) !== record.dependencyHash) fail('hash', 'history capture dependencies differ');
    seenCheckpoints.set(record.id, c);
  };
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
      if ((event.scopedEdits || event.lineageVersion) && hashJson(event.scopedEdits ?? []) !== hashJson(scopedEditEntries(state, next, projectHistory(initial, events, checkpoints), event.lineageVersion ?? 1))) fail('history', 'edit lineage differs');
      if (event.fork) {
        const projection = projectHistory(initial, events, checkpoints);
        const source = [...projection.provenance.values()].at(-1)?.checkpointId ?? null;
        if (!projection.needsFork || hashJson(event.fork) !== hashJson(forkRecord(state, event.eventId, source, 'Edit after restore'))) fail('branch', 'edit fork provenance differs');
        next.branchId = event.fork.id;
      }
      if (event.lineageVersion) next.revision = bindEditRevision(next.revision, event.fork, event.scopedEdits, event.lineageVersion);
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
      if (event.payload.lineage) {
        const meta = event.payload.lineage, projection = projectHistory(initial, events, checkpoints);
        if (hashJson(meta.branch) !== hashJson(forkRecord(state, event.eventId, c.checkpoint.id, 'Restore')) || meta.beforeCursorId !== (projection.cursors.get(event.scopeId) ?? null)) fail('branch', 'restore fork/cursor differs');
        validateCapture(meta.before, state); next.branchId = meta.branch.id;
        if (meta.revisionPolicy === 'fork-bound-v1') next.revision = hashJson({ authoredRevision: next.revision, branch: meta.branch });
      }
      if (event.revision !== next.revision) fail('hash', 'restore revision differs');
      revisions.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: c.checkpoint.id, treeHash: hashScope(next, next.rootId) });
      retainCompatibleCaptures(next, true); rememberCapture(plan.interaction);
      scopedHeads.set(request.scopeId, event.eventId); state = next;
    } else if (event.kind === 'branch.forked') {
      const intent = event.originalIntent, b = event.payload;
      if (event.scopeId !== state.rootId || event.transactionId !== event.eventId || intent.eventId !== event.eventId || intent.actorId !== event.actorId || intent.expectedRevision !== state.revision || intent.branchId !== b.id || intent.label !== b.label || b.parentBranchId !== state.branchId || b.forkRevision !== state.revision || b.sourceCheckpointId !== null || event.revision !== forkRevision(state, b)) fail('branch', 'explicit fork differs');
      projectHistory(initial, [...events, event], checkpoints);
      state = { ...state, branchId: b.id, revision: event.revision };
      revisions.push({ id: state.revision, parentRevision: event.baseRevision, branchId: b.id, sourceCheckpointId: null, treeHash: hashScope(state, state.rootId) });
    } else if (event.kind === 'history.applied') {
      const intent = event.originalIntent, request = intent.request, p = event.payload, projection = projectHistory(initial, events, checkpoints);
      if (request.eventId !== event.eventId || request.actorId !== event.actorId || request.scopeId !== event.scopeId || event.transactionId !== event.eventId || p.beforeCursorId !== (projection.cursors.get(event.scopeId) ?? null) || p.previousEntryId !== (scopedHeads.get(event.scopeId) ?? null)) fail('identity', 'history intent/provenance differs');
      validateCapture(p.before, state);
      let sourceId: string, cursorId: string | null;
      if (request.direction === 'undo') {
        const undo = projection.undos.get(request.scopeId);
        if (!undo || request.targetId && request.targetId !== undo.eventId) fail('history', 'undo target differs');
        const meta = undo.kind === 'history.applied' ? undo.payload : undo.kind === 'restore.applied' ? undo.payload.lineage : null;
        if (!meta) fail('history', 'undo before-image unavailable');
        sourceId = meta.before.id; cursorId = meta.beforeCursorId;
      } else if (request.direction === 'branch') {
        const branch = request.targetId ? projection.branches.get(request.targetId) : undefined, at = branch ? states.get(branch.tipRevision) : undefined;
        if (!at || !p.source || p.source.revision !== at.revision) fail('branch', 'branch tip capture differs');
        validateCapture(p.source, at); sourceId = p.source.id; cursorId = null;
      } else {
        const target = selectHistoryTarget(state, projection, request); cursorId = target.id;
        if (target.synthetic) {
          const at = states.get(target.revision); if (!at || !p.source) fail('history', 'retained edit source unavailable');
          validateCapture(p.source, at); sourceId = p.source.id;
        } else sourceId = target.checkpointId;
      }
      const source = seenCheckpoints.get(sourceId); if (!source || sourceId !== p.sourceCheckpointId || p.plan.cursorId !== cursorId) fail('identity', 'history source differs');
      const pinned = p.plan.restore?.dependencyResolution.kit ?? null;
      if (p.source && request.direction !== 'branch' && !(['back', 'forward', 'select'].includes(request.direction) && selectHistoryTarget(state, projection, request).synthetic)) fail('identity', 'unexpected embedded history source');
      const restoreRequest = { eventId: request.eventId, actorId: request.actorId, checkpointId: source.checkpoint.id, scopeId: request.scopeId, expectedRevision: request.expectedRevision, expectedScopeHash: currentScopeHash(state, request.scopeId), statePolicy: request.statePolicy, insertion: request.insertion };
      const restore = p.plan.restore ? planRestore(state, source, restoreRequest, environment(pinned), p.plan.restore.discardedState, p.plan.restore.dependencyResolution.schemaVersion) : undefined;
      const plan = planHistory(state, source, request, cursorId, environment(pinned), restore);
      if (intent.planHash !== plan.planHash || hashJson(plan as unknown as Json) !== hashJson(p.plan as unknown as Json) || hashJson(p.branch) !== hashJson(forkRecord(state, event.eventId, sourceId, 'Restore'))) fail('hash', 'history plan/branch differs');
      const next = applyHistory(state, source, plan); next.branchId = p.branch.id;
      if (next.revision !== event.revision) fail('hash', 'history revision differs');
      revisions.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: sourceId, treeHash: hashScope(next, next.rootId) });
      retainCompatibleCaptures(next, true); rememberCapture(plan.restore?.interaction ?? null);
      scopedHeads.set(event.scopeId, event.eventId); state = next;
    } else {
      if (event.revision !== state.revision) fail('revision', 'non-design event changed design revision');
      if (event.kind === 'annotation.changed') {
        const c = event.originalIntent;
        let expected = changeAnnotation(annotations, c, c.kind === 'annotation.create' ? states.get(c.subjectRevision) : undefined);
        // Records written before root authors were stored keep their original hash.
        if (c.kind === 'annotation.create' && event.payload.actorId === undefined) { const { actorId: _, ...legacy } = expected; expected = legacy; }
        if (event.eventId !== c.eventId || event.actorId !== c.actorId || event.scopeId !== expected.nodeId || event.transactionId !== event.eventId || hashJson(expected) !== hashJson(event.payload)) fail('annotation', 'annotation intent/record differs');
        annotations.set(expected.threadId, expected);
        const versions = annotationVersions.get(expected.threadId) ?? new Set<string>(); versions.add(hashJson(expected)); annotationVersions.set(expected.threadId, versions);
      }
      if (event.kind === 'feedback.sent') {
        const c = event.originalIntent;
        validateFrozenFeedback(c.context, event.canvasId, annotations, (revision, nodeId) => { const at = states.get(revision); return !!at && (!nodeId || Object.hasOwn(at.nodes, nodeId)); }, thread => annotationVersions.get(thread.threadId)?.has(hashJson(thread)) ?? false);
        const named = c.context.checkpointId;
        if (named && seenCheckpoints.get(named)?.checkpoint.revision !== c.context.subjectRevision) fail('feedback-context', 'context names a checkpoint that is not of its subject revision');
        if (event.eventId !== c.eventId || event.actorId !== c.actorId || event.scopeId !== state.rootId || event.transactionId !== c.eventId || hashJson(c.descriptor) !== hashJson(event.payload) || hashBytes(contextBytes(c.context)) !== c.descriptor.contextHash || c.descriptor.action === 'revise-selection' && !c.context.selection || c.context.action !== undefined && c.context.action !== c.descriptor.action) fail('feedback-context', 'feedback intent/descriptor differs');
      }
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
    states.set(state.revision, state);
    seen.add(event.eventId); events.push(event); lastSeq = event.seq;
    observe?.(state, event);
  }
  const captureGroups = new Map<string, InteractionSnapshot>();
  for (const saved of captured.values()) {
    const group = captureGroups.get(saved.revision) ?? { schemaVersion: 1, revision: saved.revision, controls: [] };
    group.controls.push(saved.control); captureGroups.set(saved.revision, group);
  }
  return { state, lastSeq, revisions, events, engineVersion: ENGINE_VERSION, capturedInteractions: [...captureGroups.values()], annotations: [...annotations.values()] };
}
