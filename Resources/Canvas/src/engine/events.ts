import { z } from 'zod';
import { commandSchema, feedbackSchema, checkpointSchema, resourceSchema, actionSchema, ENGINE_VERSION, checkpointCommandSchema, restoreCommandSchema, historyCommandSchema, forkCommandSchema, branchRecordSchema, annotationCommandSchema, annotationSchema, feedbackCommandSchema, deliverySchema } from './protocol.ts';
import type { Command, DocumentState, DocumentRevision } from './protocol.ts';
import { reduce } from './reduce.ts';
import { fail, validateDocument } from './model.ts';
import { hashScope, hashJson, hashJsonTrusted } from './hash.ts';
import { adopt } from './tree.ts';
import { checkpointRecordSchema } from './checkpoints.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
import { restorePreviewSchema, planRestore, applyRestore, currentScopeHash } from './restore.ts';
import type { RollbackRetention } from './restore.ts';
import { captureDependencies, dependencyHash, registerDependency } from './dependencies.ts';
import type { Resource, Action, Json, InteractionSnapshot } from './protocol.ts';
import { validateKitManifest } from '../kit/resources.ts';
import { canonicalType } from '../kit/catalog.ts';
import { compatibleValue, constraintsFor } from '../kit/constraints.ts';
import { captureIdentity, supportsCapture } from './checkpoints.ts';
import { bindEditRevision, historyPlanSchema, HistoryProjector, forkRecord, forkRevision, selectHistoryTarget, planHistory, applyHistory, scopedEditEntries } from './branches.ts';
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
/** The document state one validated event leads to. Replay has already proved the event's own plan, so this trusts it. */
export function advance(state: DocumentState, event: EventEnvelope, checkpoints: Map<string, HydratedCheckpoint>): DocumentState {
  if (event.kind === 'mutation') {
    const next = reduce(state, event.payload);
    if (event.fork) next.branchId = event.fork.id;
    next.revision = event.revision; return next;
  }
  if (event.kind === 'restore.applied') {
    const next = applyRestore(state, checkpoints.get(event.originalIntent.request.checkpointId)!, event.payload.plan);
    if (event.payload.lineage) next.branchId = event.payload.lineage.branch.id;
    next.revision = event.revision; return next;
  }
  if (event.kind === 'branch.forked') return { ...state, branchId: event.payload.id, revision: event.revision };
  if (event.kind === 'history.applied') {
    const next = applyHistory(state, checkpoints.get(event.payload.sourceCheckpointId)!, event.payload.plan);
    next.branchId = event.payload.branch.id; next.revision = event.revision; return next;
  }
  return state;
}
/** The journal-prefix chain a snapshot references: each event folds into the digest of everything before it. */
export const chainDigest = (previous: string, event: EventEnvelope) => hashJsonTrusted({ previous, event: hashJsonTrusted(event as unknown as Json) });
/** One full document state is kept per this many events; any other revision is rebuilt from the nearest one on demand. */
export const KEYFRAME_EVERY = 32;
/** The incarnation an ID had at journal position `at`: its last change at or before it, or 0 (the initial document's). */
function incarnationAt(changes: [number, number][] | undefined, at: number): number {
  let value = 0;
  for (const [position, incarnation] of changes ?? []) { if (position > at) break; value = incarnation; }
  return value;
}
/**
 * Incremental, validating replay. `apply` checks one event against everything before it and advances; a caller that must not
 * commit an event until storage accepts it validates against `fork()`, which is a cheap copy of the bookkeeping (never of
 * document states), and keeps the fork only after the acknowledgment.
 *
 * Document states are NOT retained per revision: a deep copy of the whole document for every event is what made long
 * histories cost gigabytes. Revisions are indexed to their position in the journal and `stateAt` rebuilds one from the
 * nearest keyframe with `advance`.
 */
export class Replayer {
  initial!: DocumentState; state!: DocumentState; lastSeq = 0;
  /** Chain over every applied event: the compact reference a snapshot holds to the journal prefix stored in SQLite. */
  digest = ''; initialHash = '';
  events: EventEnvelope[] = [];
  private tail: DocumentRevision[] = [];
  checkpoints!: Map<string, HydratedCheckpoint>;
  projector!: HistoryProjector;
  annotations = new Map<string, Annotation>();
  private origin: { canvasId: string; sessionId: string } | undefined;
  private seen = new Set<string>();
  private resources = new Map<string, Resource>(); private actions = new Map<string, Action>();
  private seenCheckpoints = new Map<string, HydratedCheckpoint>(); private scopedHeads = new Map<string, string>();
  private annotationVersions = new Map<string, Set<string>>();
  private timeline: { done: number; byId: Map<string, [number, number][]> } | undefined;
  private registered = new Map<string, Resource | Action>();
  private captured = new Map<string, { revision: string; control: InteractionSnapshot['controls'][number] }>();
  private index = new Map<string, number>(); private keyframes = new Map<number, DocumentState>();
  /**
   * Set when this replayer started from a sealed snapshot (`startFrom`) instead of reducing the events before it. Those
   * events are in `events`, `index`, the dedup sets and every projection, but their intermediate documents were never built:
   * `materialize` rebuilds them from genesis the first time something asks for a state, a revision record or a keyframe
   * from before `position`, and nothing else waits for it.
   */
  private snapshotBase: { position: number; prefix: DocumentRevision[] | null } | undefined;
  private head: { revision: string; branchId: string };
  private sawCaptureSource = false;
  observe?: (state: DocumentState, event: EventEnvelope) => void;
  constructor(initial: DocumentState, identity?: { canvasId: string; sessionId: string }, checkpoints = new Map<string, HydratedCheckpoint>(), throughSeq = 0) {
    validateDocument(initial);
    this.initial = initial; this.state = initial; this.lastSeq = throughSeq; this.origin = identity; this.checkpoints = checkpoints;
    this.initialHash = hashJson(initial); this.digest = this.initialHash;
    this.projector = new HistoryProjector(initial, checkpoints); this.index.set(initial.revision, 0);
    this.head = { revision: initial.revision, branchId: initial.branchId };
  }
  /** Every revision the design passed through, oldest first. A replayer that started from a snapshot builds the part before it on first read. */
  get revisions(): DocumentRevision[] { this.materialize(); return this.tail; }
  get position() { return this.events.length; }
  /** The bookkeeping a candidate event is validated against; `checkpoints` may add the candidate's own. */
  fork(checkpoints = this.checkpoints): Replayer {
    const next = Object.create(Replayer.prototype) as Replayer;
    Object.assign(next, { initial: this.initial, state: this.state, lastSeq: this.lastSeq, digest: this.digest, initialHash: this.initialHash, origin: this.origin, observe: this.observe,
      events: [...this.events], tail: [...this.tail], snapshotBase: this.snapshotBase && { ...this.snapshotBase }, head: { ...this.head }, sawCaptureSource: this.sawCaptureSource, checkpoints, projector: this.projector.fork(checkpoints), annotations: new Map(this.annotations),
      seen: new Set(this.seen), resources: new Map(this.resources), actions: new Map(this.actions), seenCheckpoints: new Map(this.seenCheckpoints), scopedHeads: new Map(this.scopedHeads),
      annotationVersions: new Map([...this.annotationVersions].map(([key, value]) => [key, new Set(value)])), registered: new Map(this.registered), captured: new Map(this.captured),
      index: new Map(this.index), keyframes: new Map(this.keyframes) });
    return next;
  }
  /** The state after the last event that left the document at `revision`, rebuilt from the nearest keyframe. */
  /**
   * What a rollback to `source` leaves tombstoned, from the journal so far. These records, and only these, keep a removed node ID tombstoned:
   * - a checkpoint made by `checkpoint.create`: every node ID in it, and every node its dependencies reference (external and inherited cross-node edges), on any branch;
   * - an annotation: its `nodeId` and its `fallback.ancestry` IDs;
   * - a sent comment (`feedback.sent`, the delivery outbox's frozen context): its selection node and its threads' `nodeId` and ancestry.
   * The before/source captures history takes of itself (`history-` checkpoints, carried by `restore.applied` lineage and `history.applied`) do NOT count. That is an explicit,
   * approved exception: the maintainer's ruling "Bookkeeping, not public" (rollback-ids brief, Ruling 2; Kepler P2-2). They are rollback bookkeeping, never public: every public
   * entry point that takes a checkpoint ID refuses one (`CanvasEngine.requireUserCheckpoint`, code `checkpoint_internal`), and only undo and history apply read them. Counting
   * them would hold every abandoned node, so no rollback could free an ID.
   */
  rollbackRetention(source: HydratedCheckpoint): RollbackRetention {
    const referenced = new Set<string>(), thread = (t: Annotation) => { referenced.add(t.nodeId); for (const id of t.fallback.ancestry) referenced.add(id); };
    for (const event of this.events) {
      if (event.kind === 'checkpoint.created') {
        for (const id of Object.keys(event.payload.nodes)) referenced.add(id);
        // The nodes its semantic dependencies point at (external and inherited references) are not in its node set but it still names them.
        const held = this.seenCheckpoints.get(event.payload.id)?.dependencies;
        for (const ref of held?.nodeReferences ?? []) referenced.add(ref.to);
        for (const id of held?.inheritedContext.nodeRefs ?? []) referenced.add(id);
      }
      else if (event.kind === 'annotation.changed') thread(event.payload);
      else if (event.kind === 'feedback.sent') {
        const { selection, threads } = event.originalIntent.context;
        if (selection) referenced.add(selection.nodeId);
        threads.forEach(thread);
      }
    }
    // Where each span-deleted ID was when it was deleted. An ID's tombstone may be one of several (a rollback frees an ID, which can then be deleted again), so
    // the deletion that counts is the LATEST event whose result tombstones it and whose pre-state did not. Within a mutation the operations are replayed in order
    // over the pre-state's parent links, so a node moved out and removed in one command locates as outside. An ID the journal cannot place stays out of the answer.
    const deletedWithin = (scopeId: string, ids: readonly string[]) => {
      const pending = new Set(ids), inside = new Set<string>();
      const within = (parents: Map<string, string>, id: string) => { for (let at: string | undefined = id; at !== undefined; at = parents.get(at)) if (at === scopeId) return true; return false; };
      for (let i = this.events.length - 1; i >= 0 && pending.size; i--) {
        const event = this.events[i];
        if (event.kind !== 'mutation' && event.kind !== 'restore.applied' && event.kind !== 'history.applied') continue;
        if (event.kind === 'mutation' && !event.payload.operations.some(op => op.op === 'remove')) continue;
        const before = this.stateAt(event.baseRevision), after = this.stateAt(event.revision);
        if (!before || !after) continue;
        const was = new Set(before.tombstones), now = new Set(after.tombstones);
        const here = [...pending].filter(id => now.has(id) && !was.has(id));
        if (!here.length) continue;
        const parents = new Map<string, string>(), kids = new Map<string, string[]>();
        for (const node of Object.values(before.nodes)) { kids.set(node.id, [...node.children]); for (const child of node.children) parents.set(child, node.id); }
        const found = new Set<string>();
        if (event.kind === 'mutation') {
          const subtree = (id: string): string[] => [id, ...(kids.get(id) ?? []).flatMap(subtree)];
          for (const op of event.payload.operations) {
            if (op.op === 'insert') { parents.set(op.node.id, op.parentId); kids.set(op.node.id, []); kids.set(op.parentId, [...(kids.get(op.parentId) ?? []), op.node.id]); }
            else if (op.op === 'move' || op.op === 'remove') {
              const from = parents.get(op.nodeId);
              if (from !== undefined) kids.set(from, (kids.get(from) ?? []).filter(id => id !== op.nodeId));
              if (op.op === 'move') { parents.set(op.nodeId, op.parentId); kids.set(op.parentId, [...(kids.get(op.parentId) ?? []), op.nodeId]); }
              else for (const id of subtree(op.nodeId)) if (here.includes(id) && !found.has(id)) { found.add(id); if (within(parents, id)) inside.add(id); }
            }
          }
        } else for (const id of here) if (Object.hasOwn(before.nodes, id)) { found.add(id); if (within(parents, id)) inside.add(id); }
        for (const id of found) pending.delete(id);
        // An ID this event tombstoned that the walk never reached is unplaceable; it is the current lifetime, so it stays retired.
        for (const id of here) pending.delete(id);
      }
      return inside;
    };
    return { referenced, baseTombstones: this.stateAt(source.checkpoint.revision)?.tombstones ?? null, deletedWithin };
  }
  /**
   * Whether `nodeId` as it is now is the node that existed at `subjectRevision`: the same incarnation. An incarnation is named by the journal position of the event that made it:
   * a mutation's insert of the ID starts a new one, and a restore, undo, history apply or branch adoption that brings the ID back gives it the incarnation it had in the source
   * it restores from (the source's revision S: `incarnationAt(S)`). A removal leaves nothing to track, since only an insert or a restore can bring an ID back. The initial
   * document's nodes are incarnation 0. So an anchor made against incarnation B is orphaned once undo restores incarnation A, and a late anchor of A attaches again. Nothing
   * is stored in the document; it is derived from the journal prefix, so replay and sealed-snapshot recovery agree. Journals recorded before rollbacks freed IDs never insert an ID twice and
   * restore it only from its own incarnation, so for them this is always true.
   */
  sameIncarnation(nodeId: string, subjectRevision: string): boolean {
    const at = this.index.get(subjectRevision);
    if (at === undefined) return true;
    const changes = this.incarnations().byId.get(nodeId);
    return incarnationAt(changes, at) === incarnationAt(changes, Infinity);
  }
  /** Per ID, the (journal position, incarnation) changes in order; extended event by event, never rebuilt. */
  private incarnations() {
    const timeline = this.timeline ??= { done: 0, byId: new Map<string, [number, number][]>() };
    for (; timeline.done < this.events.length; timeline.done++) {
      const event = timeline.done, position = event + 1, e = this.events[event];
      const set = (id: string, incarnation: number) => { const list = timeline.byId.get(id) ?? []; list.push([position, incarnation]); timeline.byId.set(id, list); };
      const restored = (scopeId: string, operations: readonly { op: string; node?: { id: string } }[], sourceId: string) => {
        const source = this.checkpoints.get(sourceId)?.checkpoint.revision, sourceAt = source === undefined ? undefined : this.index.get(source);
        if (sourceAt === undefined) return;
        for (const id of new Set([scopeId, ...operations.flatMap(op => op.op === 'insert' && op.node ? [op.node.id] : [])])) set(id, incarnationAt(timeline.byId.get(id), sourceAt));
      };
      if (e.kind === 'mutation') for (const op of e.payload.operations) { if (op.op === 'insert') set(op.node.id, position); }
      else if (e.kind === 'restore.applied') restored(e.originalIntent.request.scopeId, e.payload.plan.operations, e.payload.sourceCheckpointId);
      else if (e.kind === 'history.applied' && e.payload.plan.restore) restored(e.scopeId, e.payload.plan.restore.operations, e.payload.sourceCheckpointId);
    }
    return timeline;
  }
  stateAt(revision: string): DocumentState | undefined {
    const at = this.index.get(revision);
    return at === undefined ? undefined : this.stateAtPosition(at);
  }
  private stateAtPosition(position: number): DocumentState {
    if (position === this.events.length) return this.state;
    const at = this.snapshotBase?.position ?? 0;
    // From a snapshot the documents before it do not exist yet; the snapshot itself is the nearest keyframe at or after it.
    if (position < at) this.materialize();
    const base = Math.max(Math.floor(position / KEYFRAME_EVERY) * KEYFRAME_EVERY, position >= at ? at : 0);
    let state = base === 0 ? this.initial : this.keyframes.get(base)!;
    for (let i = base; i < position; i++) state = advance(state, this.events[i], this.checkpoints);
    return state;
  }
  /** Every state-changing event after the last time the document was at `revision`, with the state it produced. Undefined if it never was. */
  after(revision: string): { state: DocumentState; event: EventEnvelope }[] | undefined {
    const at = this.index.get(revision); if (at === undefined) return undefined;
    const steps: { state: DocumentState; event: EventEnvelope }[] = [];
    let state = this.stateAtPosition(at);
    for (let i = at; i < this.events.length; i++) { state = advance(state, this.events[i], this.checkpoints); steps.push({ state, event: this.events[i] }); }
    return steps;
  }
  /**
   * The documents before a snapshot, rebuilt from genesis with the engine's own `advance`. The journal prefix was already
   * validated when it was written, and its digest was checked against the sealed snapshot, so this only re-derives states;
   * its last state must equal the snapshot's, or the snapshot did not come from this journal and nothing may rely on it.
   */
  private materialize() {
    const base = this.snapshotBase;
    if (!base || base.prefix) return;
    const prefix: DocumentRevision[] = [];
    let state = this.initial;
    for (let i = 0; i < base.position; i++) {
      const event = this.events[i], next = advance(state, event, this.checkpoints);
      if (event.kind === 'mutation' || event.kind === 'restore.applied' || event.kind === 'history.applied') {
        prefix.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: event.kind === 'mutation' ? null : event.payload.sourceCheckpointId, treeHash: hashScope(next, next.rootId) });
      } else if (event.kind === 'branch.forked') {
        prefix.push({ id: next.revision, parentRevision: event.baseRevision, branchId: event.payload.id, sourceCheckpointId: null, treeHash: hashScope(next, next.rootId) });
      }
      state = next;
      if ((i + 1) % KEYFRAME_EVERY === 0 && i + 1 < base.position) this.keyframes.set(i + 1, state);
    }
    if (hashJson(state as unknown as Json) !== hashJson(this.keyframes.get(base.position) as unknown as Json)) fail('hash', 'snapshot state differs from committed history');
    base.prefix = prefix; this.tail.unshift(...prefix);
  }
  /**
   * Folds in an event at or before a sealed snapshot WITHOUT reducing it: everything the event leaves behind that does not need a
   * document (identity and sequence, the dedup and dependency indexes, annotations, checkpoints, the history projection, the
   * revision index and the journal digest). The event is trusted to have been validated when it was committed; the caller proves
   * it is the journal the snapshot was sealed over by comparing `digest` before it calls `startFrom`.
   */
  absorb(event: EventEnvelope): EventEnvelope {
    this.origin ??= { canvasId: event.canvasId, sessionId: event.sessionId };
    if (event.canvasId !== this.origin.canvasId || event.sessionId !== this.origin.sessionId || event.documentId !== this.initial.documentId) fail('identity', 'foreign replay event');
    if (event.seq !== this.lastSeq + 1) fail('sequence', 'journal must be contiguous');
    if (this.seen.has(event.eventId)) fail('identity', 'duplicate journal event ID');
    if (event.branchId !== this.head.branchId || event.baseRevision !== this.head.revision) fail('stale', 'event base differs');
    if (event.kind === 'mutation') {
      const c = event.payload;
      if (c.eventId !== event.eventId || c.actorId !== event.actorId || c.scopeId !== event.scopeId || c.branchId !== event.branchId || c.baseRevision !== event.baseRevision || c.transactionId !== event.transactionId) fail('identity', 'command/envelope mismatch');
      this.head = { revision: event.revision, branchId: event.fork?.id ?? this.head.branchId };
    } else if (event.kind === 'restore.applied') {
      this.head = { revision: event.revision, branchId: event.payload.lineage?.branch.id ?? this.head.branchId };
      this.scopedHeads.set(event.originalIntent.request.scopeId, event.eventId);
      this.sawCaptureSource ||= !!event.payload.plan.interaction;
    } else if (event.kind === 'branch.forked') {
      this.head = { revision: event.revision, branchId: event.payload.id };
    } else if (event.kind === 'history.applied') {
      this.head = { revision: event.revision, branchId: event.payload.branch.id };
      this.scopedHeads.set(event.scopeId, event.eventId);
      this.sawCaptureSource ||= !!event.payload.plan.restore?.interaction;
    } else {
      if (event.revision !== this.head.revision) fail('revision', 'non-design event changed design revision');
      if (event.kind === 'annotation.changed') {
        const thread = structuredClone(event.payload);
        this.annotations.set(thread.threadId, thread);
        const versions = this.annotationVersions.get(thread.threadId) ?? new Set<string>(); versions.add(hashJson(thread)); this.annotationVersions.set(thread.threadId, versions);
      }
      if (event.kind === 'resource') { registerDependency(this.registered, event.payload); this.resources.set(event.payload.resourceId, event.payload); }
      if (event.kind === 'action') { registerDependency(this.registered, event.payload); this.actions.set(event.payload.actionId, event.payload); }
      if (event.kind === 'checkpoint.created') {
        const hydrated = this.checkpoints.get(event.payload.id);
        if (!hydrated) fail('identity', 'checkpoint intent/record mismatch');
        this.seenCheckpoints.set(event.payload.id, hydrated); this.sawCaptureSource ||= hydrated.checkpoint.interactionBlobHash !== null;
      }
    }
    this.projector.apply(event);
    this.seen.add(event.eventId); this.events.push(event); this.lastSeq = event.seq;
    this.digest = chainDigest(this.digest, event);
    this.index.set(this.head.revision, this.events.length);
    return event;
  }
  /**
   * Makes `snapshot` the document after every event absorbed so far. The caller has already checked the snapshot against the
   * journal digest, its own identity and its state hash; this checks it also describes where the absorbed journal ended.
   */
  startFrom(snapshot: { state: DocumentState; captured?: { revision: string; control: InteractionSnapshot['controls'][number] }[] }) {
    const captured = snapshot.captured ?? [];
    if (snapshot.state.revision !== this.head.revision || snapshot.state.branchId !== this.head.branchId) fail('hash', 'snapshot state differs from committed history');
    // A capture can only come from an event that carries an interaction snapshot; a sealed snapshot cannot invent one.
    if (captured.length && !this.sawCaptureSource) fail('hash', 'snapshot holds captures no event produced');
    // And a capture the engine keeps is always one the document still has a capturable control for.
    for (const { control } of captured) {
      const node = Object.hasOwn(snapshot.state.nodes, control.nodeId) ? snapshot.state.nodes[control.nodeId] : undefined;
      if (!node || !supportsCapture(node) || control.identity !== captureIdentity(node)) fail('hash', 'snapshot holds a capture its document cannot have');
    }
    this.state = adopt(snapshot.state);
    this.captured = new Map(captured.map(c => [c.control.nodeId, c]));
    this.snapshotBase = { position: this.events.length, prefix: this.events.length ? null : [] };
    this.keyframes.set(this.events.length, this.state);
  }
  /** The captured control state in the order it is held, for a snapshot to carry. It cannot be rebuilt without the documents it was filtered against. */
  capturedEntries() { return [...this.captured.values()]; }
  private environment(kit: unknown) { return { resources: [...this.resources.values()], actions: [...this.actions.values()], kit: kit ? validateKitManifest(kit, 'retained') : null }; }
  private validateCapture(record: z.infer<typeof checkpointRecordSchema>, at: DocumentState) {
    const c = this.checkpoints.get(record.id);
    if (!c || this.seenCheckpoints.has(record.id) || hashJson(c.checkpoint) !== hashJson(record) || record.documentId !== at.documentId || record.revision !== at.revision || record.branchId !== at.branchId || record.scopeId !== at.rootId || hashScope(at, at.rootId) !== record.treeHash) fail('identity', 'history before/source capture differs');
    const deps = captureDependencies(at, at.rootId, this.environment(c.dependencies.kit), false, undefined, c.dependencies.schemaVersion);
    if (dependencyHash(deps) !== record.dependencyHash) fail('hash', 'history capture dependencies differ');
    this.seenCheckpoints.set(record.id, c);
  }
  private retainCompatibleCaptures(next: DocumentState, restoring: boolean) {
    const state = this.state;
    for (const [id, saved] of this.captured) {
      const node = Object.hasOwn(next.nodes, id) ? next.nodes[id] : undefined, previous = Object.hasOwn(state.nodes, id) ? state.nodes[id] : undefined, value = saved.control.value;
      const type = node ? canonicalType(node.type) : '';
      // A deletion discards the saved state permanently. Later resurrection of that ID
      // needs another explicit captured restore; a default restore cannot revive it.
      const reset = !restoring && previous && node && ['valueReset', 'value', 'checked', 'selected', 'open', 'expanded'].some(key => hashJson(previous.props[key] ?? null) !== hashJson(node.props[key] ?? null));
      if (!node || !previous || !supportsCapture(node) || saved.control.identity !== captureIdentity(node) || reset ||
          typeof value === 'string' && (!compatibleValue(value, constraintsFor(node, type)) || ['Picker', 'PopUpButton'].includes(type) && !node.children.some(child => String(next.nodes[child].props.value ?? '') === value))) this.captured.delete(id);
    }
  }
  private rememberCapture(snapshot: InteractionSnapshot | null) {
    for (const control of snapshot?.controls ?? []) this.captured.set(control.nodeId, { revision: snapshot!.revision, control });
  }
  /** `decoded` says `raw` already came out of the envelope schema (recovery parses once, for hydration, and must not parse again). */
  apply(raw: unknown, decoded = false): EventEnvelope {
    const event = decoded ? raw as EventEnvelope : decodeEvent(raw), initial = this.initial, checkpoints = this.checkpoints;
    let state = this.state;
    this.origin ??= { canvasId: event.canvasId, sessionId: event.sessionId };
    if (event.canvasId !== this.origin.canvasId || event.sessionId !== this.origin.sessionId || event.documentId !== state.documentId) fail('identity', 'foreign replay event');
    if (event.seq !== this.lastSeq + 1) fail('sequence', 'journal must be contiguous');
    if (this.seen.has(event.eventId)) fail('identity', 'duplicate journal event ID');
    if (event.branchId !== state.branchId || event.baseRevision !== state.revision) fail('stale', 'event base differs');
    if (event.kind === 'mutation') {
      const c = event.payload;
      if (c.eventId !== event.eventId || c.actorId !== event.actorId || c.scopeId !== event.scopeId || c.branchId !== event.branchId || c.baseRevision !== event.baseRevision || c.transactionId !== event.transactionId) fail('identity', 'command/envelope mismatch');
      const next = reduce(state, c);
      if ((event.scopedEdits || event.lineageVersion) && hashJson(event.scopedEdits ?? []) !== hashJson(scopedEditEntries(state, next, this.projector, event.lineageVersion ?? 1))) fail('history', 'edit lineage differs');
      if (event.fork) {
        const projection = this.projector;
        const source = [...projection.provenance.values()].at(-1)?.checkpointId ?? null;
        if (!projection.needsFork || hashJson(event.fork) !== hashJson(forkRecord(state, event.eventId, source, 'Edit after restore'))) fail('branch', 'edit fork provenance differs');
        next.branchId = event.fork.id;
      }
      if (event.lineageVersion) next.revision = bindEditRevision(next.revision, event.fork, event.scopedEdits, event.lineageVersion);
      if (next.revision !== event.revision) fail('hash', 'derived revision differs');
      this.tail.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: null, treeHash: hashScope(next, next.rootId) });
      this.retainCompatibleCaptures(next, false); state = next;
    } else if (event.kind === 'restore.applied') {
      const intent = event.originalIntent, request = intent.request, c = this.seenCheckpoints.get(request.checkpointId);
      if (!c || request.eventId !== event.eventId || request.actorId !== event.actorId || request.scopeId !== event.scopeId || event.transactionId !== event.eventId || event.payload.sourceCheckpointId !== c.checkpoint.id || event.payload.previousEntryId !== (this.scopedHeads.get(request.scopeId) ?? null)) fail('identity', 'restore intent/provenance mismatch');
      const pinnedKit = event.payload.plan.dependencyResolution.kit;
      const plan = planRestore(state, c, request, { resources: [...this.resources.values()], actions: [...this.actions.values()], kit: pinnedKit ? validateKitManifest(pinnedKit, 'retained') : null }, event.payload.plan.discardedState, event.payload.plan.dependencyResolution.schemaVersion, event.payload.plan.released && this.rollbackRetention(c));
      if (intent.planHash !== plan.planHash || hashJson(plan as unknown as Json) !== hashJson(event.payload.plan as unknown as Json)) fail('hash', 'restore plan differs');
      const next = applyRestore(state, c, plan);
      if (event.payload.lineage) {
        const meta = event.payload.lineage, projection = this.projector;
        if (hashJson(meta.branch) !== hashJson(forkRecord(state, event.eventId, c.checkpoint.id, 'Restore')) || meta.beforeCursorId !== (projection.cursors.get(event.scopeId) ?? null)) fail('branch', 'restore fork/cursor differs');
        this.validateCapture(meta.before, state); next.branchId = meta.branch.id;
        if (meta.revisionPolicy === 'fork-bound-v1') next.revision = hashJson({ authoredRevision: next.revision, branch: meta.branch });
      }
      if (event.revision !== next.revision) fail('hash', 'restore revision differs');
      this.tail.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: c.checkpoint.id, treeHash: hashScope(next, next.rootId) });
      this.retainCompatibleCaptures(next, true); this.rememberCapture(plan.interaction);
      this.scopedHeads.set(request.scopeId, event.eventId); state = next;
    } else if (event.kind === 'branch.forked') {
      const intent = event.originalIntent, b = event.payload;
      if (event.scopeId !== state.rootId || event.transactionId !== event.eventId || intent.eventId !== event.eventId || intent.actorId !== event.actorId || intent.expectedRevision !== state.revision || intent.branchId !== b.id || intent.label !== b.label || b.parentBranchId !== state.branchId || b.forkRevision !== state.revision || b.sourceCheckpointId !== null || event.revision !== forkRevision(state, b)) fail('branch', 'explicit fork differs');
      state = { ...state, branchId: b.id, revision: event.revision };
      this.tail.push({ id: state.revision, parentRevision: event.baseRevision, branchId: b.id, sourceCheckpointId: null, treeHash: hashScope(state, state.rootId) });
    } else if (event.kind === 'history.applied') {
      const intent = event.originalIntent, request = intent.request, p = event.payload, projection = this.projector;
      if (request.eventId !== event.eventId || request.actorId !== event.actorId || request.scopeId !== event.scopeId || event.transactionId !== event.eventId || p.beforeCursorId !== (projection.cursors.get(event.scopeId) ?? null) || p.previousEntryId !== (this.scopedHeads.get(event.scopeId) ?? null)) fail('identity', 'history intent/provenance differs');
      this.validateCapture(p.before, state);
      let sourceId: string, cursorId: string | null;
      if (request.direction === 'undo') {
        const undo = projection.undos.get(request.scopeId);
        if (!undo || request.targetId && request.targetId !== undo.eventId) fail('history', 'undo target differs');
        const meta = undo.kind === 'history.applied' ? undo.payload : undo.kind === 'restore.applied' ? undo.payload.lineage : null;
        if (!meta) fail('history', 'undo before-image unavailable');
        sourceId = meta.before.id; cursorId = meta.beforeCursorId;
      } else if (request.direction === 'branch') {
        const branch = request.targetId ? projection.branches.get(request.targetId) : undefined, at = branch ? this.stateAt(branch.tipRevision) : undefined;
        if (!at || !p.source || p.source.revision !== at.revision) fail('branch', 'branch tip capture differs');
        this.validateCapture(p.source, at); sourceId = p.source.id; cursorId = null;
      } else {
        const target = selectHistoryTarget(state, projection, request); cursorId = target.id;
        if (target.synthetic) {
          const at = this.stateAt(target.revision); if (!at || !p.source) fail('history', 'retained edit source unavailable');
          this.validateCapture(p.source, at); sourceId = p.source.id;
        } else sourceId = target.checkpointId;
      }
      const source = this.seenCheckpoints.get(sourceId); if (!source || sourceId !== p.sourceCheckpointId || p.plan.cursorId !== cursorId) fail('identity', 'history source differs');
      const pinned = p.plan.restore?.dependencyResolution.kit ?? null;
      if (p.source && request.direction !== 'branch' && !(['back', 'forward', 'select'].includes(request.direction) && selectHistoryTarget(state, projection, request).synthetic)) fail('identity', 'unexpected embedded history source');
      const restoreRequest = { eventId: request.eventId, actorId: request.actorId, checkpointId: source.checkpoint.id, scopeId: request.scopeId, expectedRevision: request.expectedRevision, expectedScopeHash: currentScopeHash(state, request.scopeId), statePolicy: request.statePolicy, insertion: request.insertion };
      const restore = p.plan.restore ? planRestore(state, source, restoreRequest, this.environment(pinned), p.plan.restore.discardedState, p.plan.restore.dependencyResolution.schemaVersion, (p.plan.restore.released ?? p.plan.released) && this.rollbackRetention(source)) : undefined;
      const plan = planHistory(state, source, request, cursorId, this.environment(pinned), restore, (p.plan.restore?.released ?? p.plan.released) && this.rollbackRetention(source));
      if (intent.planHash !== plan.planHash || hashJson(plan as unknown as Json) !== hashJson(p.plan as unknown as Json) || hashJson(p.branch) !== hashJson(forkRecord(state, event.eventId, sourceId, 'Restore'))) fail('hash', 'history plan/branch differs');
      const next = applyHistory(state, source, plan); next.branchId = p.branch.id;
      if (next.revision !== event.revision) fail('hash', 'history revision differs');
      this.tail.push({ id: next.revision, parentRevision: state.revision, branchId: next.branchId, sourceCheckpointId: sourceId, treeHash: hashScope(next, next.rootId) });
      this.retainCompatibleCaptures(next, true); this.rememberCapture(plan.restore?.interaction ?? null);
      this.scopedHeads.set(event.scopeId, event.eventId); state = next;
    } else {
      if (event.revision !== state.revision) fail('revision', 'non-design event changed design revision');
      if (event.kind === 'annotation.changed') {
        const c = event.originalIntent;
        let expected = changeAnnotation(this.annotations, c, c.kind === 'annotation.create' ? this.stateAt(c.subjectRevision) : undefined);
        // Records written before root authors were stored keep their original hash.
        if (c.kind === 'annotation.create' && event.payload.actorId === undefined) { const { actorId: _, ...legacy } = expected; expected = legacy; }
        if (event.eventId !== c.eventId || event.actorId !== c.actorId || event.scopeId !== expected.nodeId || event.transactionId !== event.eventId || hashJson(expected) !== hashJson(event.payload)) fail('annotation', 'annotation intent/record differs');
        this.annotations.set(expected.threadId, expected);
        const versions = this.annotationVersions.get(expected.threadId) ?? new Set<string>(); versions.add(hashJson(expected)); this.annotationVersions.set(expected.threadId, versions);
      }
      if (event.kind === 'feedback.sent') {
        const c = event.originalIntent;
        validateFrozenFeedback(c.context, event.canvasId, this.annotations, (revision, nodeId) => { const at = this.stateAt(revision); return !!at && (!nodeId || Object.hasOwn(at.nodes, nodeId) && (!Object.hasOwn(state.nodes, nodeId) || this.sameIncarnation(nodeId, revision))); }, thread => this.annotationVersions.get(thread.threadId)?.has(hashJson(thread)) ?? false);
        const named = c.context.checkpointId;
        if (named && this.seenCheckpoints.get(named)?.checkpoint.revision !== c.context.subjectRevision) fail('feedback-context', 'context names a checkpoint that is not of its subject revision');
        if (event.eventId !== c.eventId || event.actorId !== c.actorId || event.scopeId !== state.rootId || event.transactionId !== c.eventId || hashJson(c.descriptor) !== hashJson(event.payload) || hashBytes(contextBytes(c.context)) !== c.descriptor.contextHash || c.descriptor.action === 'revise-selection' && !c.context.selection || c.context.action !== undefined && c.context.action !== c.descriptor.action) fail('feedback-context', 'feedback intent/descriptor differs');
      }
      if (event.kind === 'resource') { registerDependency(this.registered, event.payload); this.resources.set(event.payload.resourceId, event.payload); }
      if (event.kind === 'action') { registerDependency(this.registered, event.payload); this.actions.set(event.payload.actionId, event.payload); }
      if (event.kind === 'checkpoint.created') {
        const c = event.payload, intent = event.originalIntent, hydrated = checkpoints.get(c.id);
        if (!hydrated || this.seenCheckpoints.has(c.id) || hashJson(hydrated.checkpoint) !== hashJson(c) || c.seq !== event.seq || c.revision !== state.revision || c.documentId !== state.documentId || c.branchId !== state.branchId || c.scopeId !== event.scopeId || intent.eventId !== event.eventId || intent.actorId !== event.actorId || intent.expectedRevision !== state.revision || intent.scopeId !== c.scopeId || intent.checkpointId !== c.id || intent.label !== c.label || intent.parentCheckpointId !== c.parentCheckpointId || event.transactionId !== event.eventId || (!!intent.capture !== !!hydrated.interaction)) fail('identity', 'checkpoint intent/record mismatch');
        if (c.parentCheckpointId) {
          const parent = this.seenCheckpoints.get(c.parentCheckpointId);
          if (!parent || parent.checkpoint.scopeId === c.scopeId || !Object.hasOwn(parent.nodes, c.scopeId)) fail('identity', 'checkpoint grouping parent is not a containing ancestor');
        }
        if (hashScope(state, c.scopeId) !== c.treeHash) fail('hash', 'checkpoint differs from authored subtree');
        const deps = captureDependencies(state, c.scopeId, { resources: [...this.resources.values()], actions: [...this.actions.values()], kit: null }, false, undefined, hydrated.dependencies.schemaVersion); deps.kit = hydrated.dependencies.kit;
        if (dependencyHash(deps) !== c.dependencyHash) fail('hash', 'checkpoint dependencies differ');
        this.seenCheckpoints.set(c.id, hydrated);
        this.rememberCapture(hydrated.interaction);
      }
    }
    this.projector.apply(event);
    this.state = state; this.seen.add(event.eventId); this.events.push(event); this.lastSeq = event.seq;
    this.digest = chainDigest(this.digest, event);
    this.index.set(state.revision, this.events.length);
    if (this.events.length % KEYFRAME_EVERY === 0) this.keyframes.set(this.events.length, state);
    this.observe?.(state, event);
    return event;
  }
  result() {
    const replayer = this;
    const captureGroups = new Map<string, InteractionSnapshot>();
    for (const saved of this.captured.values()) {
      const group = captureGroups.get(saved.revision) ?? { schemaVersion: 1, revision: saved.revision, controls: [] };
      group.controls.push(saved.control); captureGroups.set(saved.revision, group);
    }
    return { state: this.state, lastSeq: this.lastSeq, get revisions() { return replayer.revisions; }, events: this.events, engineVersion: ENGINE_VERSION, capturedInteractions: [...captureGroups.values()], annotations: [...this.annotations.values()] };
  }
}
export function replay(initial: DocumentState, input: unknown[], throughSeq = 0, identity?: { canvasId: string; sessionId: string }, checkpoints = new Map<string, HydratedCheckpoint>(), observe?: (state: DocumentState, event: EventEnvelope) => void) {
  const replayer = new Replayer(initial, identity, checkpoints, throughSeq); replayer.observe = observe;
  for (const raw of input) replayer.apply(raw);
  return replayer.result();
}
