import { changeAnnotation, annotationView } from './annotations.ts';
import { freezeFeedback, contextBytes, feedbackBlobRefs, validateFrozenFeedback } from './feedback.ts';
import type { Annotation, FeedbackContext, DeliveryDescriptor } from './protocol.ts';
import { engineCommandSchema, commitAckSchema, ENGINE_VERSION, historyRequestSchema, MAX_APPEND_BLOB_REFS } from './protocol.ts';
import type { CanvasHost, EngineLease, EngineCommand, DocumentState, CommitAck, Json, RecoveryBundle, RestoreRequest, InteractionSnapshot, Resource, Action, HistoryRequest } from './protocol.ts';
import { prepareMutation, pendingEventSchema, Replayer } from './events.ts';
import type { PendingEnvelope, EventEnvelope } from './events.ts';
import { reduce } from './reduce.ts';
import { fail } from './model.ts';
import { hashJson, hashScope } from './hash.ts';
import { recoverCanvas, metadataCommandSchema, originalCommand, encodeSnapshot } from './recovery.ts';
import type { EngineSnapshot, MetadataCommand, RecoveryReport, RecoveryTimings, RequestRecord, CheckpointHydrator } from './recovery.ts';
import { hashBytes } from '../host/storage.ts';
import { captureCheckpoint, loadCheckpoint, checkpointBlobRefs, isPendingCheckpoint } from './checkpoints.ts';
import type { HydratedCheckpoint, BlobWrite } from './checkpoints.ts';
import { captureDependencies, compareDependencies, registerDependency, inheritedContext, compareInheritedContext } from './dependencies.ts';
import type { DependencyEnvironment } from './dependencies.ts';
import { planRestore, applyRestore, sealRestorePlan } from './restore.ts';
import type { RestorePreview } from './restore.ts';
import { bindEditRevision, historyView, selectHistoryTarget, forkRecord, forkRevision, planHistory, applyHistory, scopedEditEntries } from './branches.ts';
import type { HistoryPlan } from './branches.ts';
import { captureKitResources, validateKitManifest } from '../kit/resources.ts';
import { declarationOf } from './screens.ts';
import { buildCheckpointExport, STATIC_STYLESHEET } from './export.ts';
import type { PlayerBundle } from './export.ts';
import { renderStaticPage } from '../renderer/static.ts';
import { createRenderPlan } from '../renderer/plan.ts';

export type EngineOptions = {
  lease: EngineLease; initial: DocumentState; sessionId: string; snapshotEvery?: number;
  resourceReader?: (file: string) => Promise<Uint8Array>;
  captureInteraction?: (revision: string, scopeId: string) => Promise<InteractionSnapshot>;
  preflight?: (state: DocumentState) => void;
  previewInteraction?: (revision: string, state: DocumentState, scopeId: string, interaction: InteractionSnapshot | null) => Promise<RestorePreview['discardedState']>;
};
type Prepared = { event: PendingEnvelope; blobs?: BlobWrite[]; checkpoint?: HydratedCheckpoint; checkpoints?: HydratedCheckpoint[]; blobRefs?: string[]; deliveries?: DeliveryDescriptor[]; };
export class CanvasEngine {
  private current!: EngineSnapshot;
  /** The validated journal, folded once. Commands validate against a cheap fork of it, never a replay from genesis. */
  private replayer!: Replayer;
  private snapshotNote: { seq: number; reason: string } | null = null;
  private recoveryNote: RecoveryReport | null = null;
  private recoveryTime: RecoveryTimings | null = null;
  /** Checkpoints of a sealed snapshot's prefix are verified after ready (see CheckpointHydrator); anything that reads one waits for `verified()`. */
  private hydrator: CheckpointHydrator | null = null;
  /** Set by a long full replay: the next commit carries a snapshot (through the normal leased append) so the next open starts from it. */
  private sealPending = false;
  private requestIndex = new Map<string, RequestRecord>();
  private eventIndex = new Map<string, EventEnvelope>();
  private checkpointIndex = new Map<string, HydratedCheckpoint>();
  /**
   * History's before/source captures (`history-…`, made by restore, history and undo commits) sit in the index beside user checkpoints, and the index has no origin field,
   * so a user checkpoint is one a `checkpoint.created` event made (a user ID that merely looks like `history-…` is a user checkpoint). A capture is rollback bookkeeping, not
   * public (the maintainer's ruling "Bookkeeping, not public", rollback-ids brief Ruling 2): no path that takes a checkpoint ID from a caller may use one. Undo and history apply read them internally.
   */
  private requireUserCheckpoint(id: string) {
    if (this.checkpointIndex.has(id) && !this.current.events.some(e => e.kind === 'checkpoint.created' && e.payload.id === id)) fail('checkpoint_internal', 'history captures are internal rollback bookkeeping; name a checkpoint you created');
  }
  private historyPreviews = new Map<string, { plan: HistoryPlan; source: HydratedCheckpoint; blobs: BlobWrite[] }>();
  private previews = new Map<string, RestorePreview>();
  private uncertainAppend = false;
  private readOnlyReasons: string[] = [];
  private recoveredCaptures: InteractionSnapshot[] = [];
  private queue: Promise<unknown> = Promise.resolve();
  private host: CanvasHost;
  private canvasId: string;
  private options: EngineOptions;
  private constructor(host: CanvasHost, canvasId: string, options: EngineOptions) { this.host = host; this.canvasId = canvasId; this.options = options; }
  static async open(host: CanvasHost, canvasId: string, options: EngineOptions) {
    const engine = new CanvasEngine(host, canvasId, { ...options, lease: structuredClone(options.lease), initial: structuredClone(options.initial) });
    await engine.serialize(() => engine.reload(undefined, true)); return engine;
  }
  private threads() { return this.replayer.annotations; }
  /** Why the last periodic snapshot was skipped, if it was. A snapshot is an optimization: its failure never refuses a command. */
  get snapshotStatus() { return this.snapshotNote ? { ...this.snapshotNote } : null; }
  /** How the last recovery got to ready: from a sealed snapshot or by full replay (and why not), and how many events were reduced versus only folded in. */
  get recoveryStatus() { return this.recoveryNote ? { ...this.recoveryNote } : null; }
  /** Where the last recovery's time went (ms), for a diagnostic: reading, decoding, hydrating, absorbing or reducing, request hashing. */
  get recoveryTimings() { return this.recoveryTime ? { ...this.recoveryTime } : null; }
  /**
   * Resolves when every retained checkpoint has been read and verified, or rejects with why one failed (and keeps rejecting: that checkpoint never
   * becomes readable). Recovery from a sealed snapshot does not wait for this; the methods that read a checkpoint's blobs (previews, restore and history,
   * inspect, export, new checkpoints) do, and the synchronous views that need a checkpoint's contents refuse with `verifying` until it has finished.
   */
  async verified(): Promise<void> { await this.hydrator?.all(); }
  /** Journaled diagnostic records in order. Producers use them for durable bindings (stream intents, adapter selection). */
  get diagnostics() { return this.current.events.flatMap(e => e.kind === 'diagnostic' ? [{ eventId: e.eventId, seq: e.seq, code: e.payload.code, explanation: e.payload.explanation }] : []); }
  get head() { return { revision: this.current.state.revision, branchId: this.current.state.branchId, rootId: this.current.state.rootId }; }
  /** The committed event for a producer-chosen event ID, so a retry can reuse its original base. */
  committedEvent(eventId: string) {
    const event = this.eventIndex.get(eventId);
    return event ? { seq: event.seq, baseRevision: event.baseRevision, branchId: event.branchId, revision: event.revision, kind: event.kind } : undefined;
  }
  /** Committed events whose producer-chosen IDs start with `prefix`, for a producer that binds a family of steps to one intent. */
  committedEventsWithPrefix(prefix: string) { return [...this.eventIndex.values()].filter(e => e.eventId.startsWith(prefix)).map(e => ({ eventId: e.eventId, seq: e.seq, revision: e.revision })); }
  get annotations() { return annotationView(this.threads().values(), this.current.state, (nodeId, revision) => this.replayer.sameIncarnation(nodeId, revision)); }
  feedbackContext(messageId: string) { const event = this.current.events.find(e => e.kind === 'feedback.sent' && e.payload.messageId === messageId); return event?.kind === 'feedback.sent' ? structuredClone(event.originalIntent.context) : null; }
  get feedback() { return structuredClone(this.current.events.flatMap(e => e.kind === 'feedback.sent' ? [e.payload] : [])); }
  private subject(revision: string) { return this.replayer.stateAt(revision); }
  freezeFeedback(subjectRevision: string, selection: FeedbackContext['selection'], action: DeliveryDescriptor['action']) {
    const threads = [...this.threads().values()].filter(t => t.status === 'open' && (action === 'send-comments' || t.nodeId === selection?.nodeId));
    // The latest retained checkpoint of the subject revision, so a message can name what was reviewed.
    const checkpointId = this.checkpoints.filter(c => c.revision === subjectRevision).at(-1)?.id;
    const frozen = freezeFeedback(this.canvasId, subjectRevision, selection, threads, action, checkpointId);
    validateFrozenFeedback(frozen.context, this.canvasId, this.threads(), (revision, nodeId) => { const at = this.subject(revision); return !!at && (!nodeId || Object.hasOwn(at.nodes, nodeId) && (!Object.hasOwn(this.current.state.nodes, nodeId) || this.replayer.sameIncarnation(nodeId, revision))); });
    return frozen;
  }
  get state(): DocumentState { return structuredClone(this.current.state); }
  get lastSeq(): number { return this.current.throughSeq; }
  get renderStatus() { return { readOnly: this.readOnlyReasons.length > 0, reasons: [...this.readOnlyReasons] }; }
  get recoveredInteractions() { return structuredClone(this.recoveredCaptures); }
  get checkpoints() { return structuredClone(this.current.events.flatMap(e => e.kind === 'checkpoint.created' ? [e.payload] : [])); }
  get history() { return this.current.events.flatMap(e => e.kind === 'restore.applied' || e.kind === 'history.applied' ? [{ id: e.eventId, scopeId: e.scopeId, previousEntryId: e.payload.previousEntryId, sourceCheckpointId: e.payload.sourceCheckpointId, resultingRevision: e.revision }] : []); }
  private retained: { index: Map<string, HydratedCheckpoint>; refs: Set<string> } | undefined;
  /** Every blob named by a checkpoint this engine has had acknowledged (the index only ever holds committed ones). */
  private retainedBlobRefs(): Set<string> {
    if (this.retained?.index !== this.checkpointIndex) this.retained = { index: this.checkpointIndex, refs: new Set([...this.checkpointIndex.values()].flatMap(checkpointBlobRefs)) };
    return this.retained.refs;
  }
  private serialize<T>(work: () => Promise<T>): Promise<T> { const next = this.queue.then(work); this.queue = next.catch(() => {}); return next; }
  private async reload(bundle?: RecoveryBundle, opening = false) {
    const { replayer, checkpoints, captures, stateHash: _, recovery, timings, hydrator, needsSnapshot, ...next } = await recoverCanvas(this.host, this.canvasId, this.options.lease, this.options.initial, this.options.sessionId, bundle);
    const pinned = [...next.events].reverse().find(e => e.kind === 'checkpoint.created' || e.kind === 'restore.applied' || e.kind === 'history.applied');
    // The one retained checkpoint recovery itself reads (to decide whether this build can still draw the newest pinned kit) is verified first.
    if (pinned?.kind === 'checkpoint.created') await hydrator.ensure(pinned.payload.id); else if (pinned?.kind === 'history.applied') await hydrator.ensure(pinned.payload.before.id);
    const kit = pinned?.kind === 'checkpoint.created' ? checkpoints.get(pinned.payload.id)!.dependencies.kit : pinned?.kind === 'restore.applied' ? pinned.payload.plan.dependencyResolution.kit : pinned?.kind === 'history.applied' ? checkpoints.get(pinned.payload.before.id)!.dependencies.kit : null;
    const readOnlyReasons = kit ? compareDependencies({ resources: [], actions: [], kit, nodeReferences: [] }, await this.dependencies(next.events), next.state, new Set()).map(c => c.explanation) : [];
    if (this.hydrator) this.hydrator.cancelled = true;
    this.hydrator = hydrator; if (hydrator.pending) void hydrator.all().catch(() => { });
    this.recoveryNote = recovery; this.recoveryTime = timings; this.sealPending = needsSnapshot; this.current = next; this.replayer = replayer; this.checkpointIndex = checkpoints; this.readOnlyReasons = readOnlyReasons; this.recoveredCaptures = captures;
    this.requestIndex = new Map(next.requests.map(r => [r.requestId, r])); this.eventIndex = new Map(next.events.map(e => [e.eventId, e])); this.previews.clear(); this.historyPreviews.clear();
    // While the host is still replaying it refuses every write, so an opening engine waits for `sealAfterReady`; a later reload runs with the host ready.
    if (needsSnapshot && !opening) void this.serialize(() => this.sealHead());
  }
  /**
   * After a long full replay, writes a snapshot of the head now instead of waiting for the next commit, so a canvas that is opened and never edited is
   * fast the next time too. The journal was just validated whole, so this is the same claim a periodic snapshot makes; it reaches native as a reference
   * to a stored blob, through the leased snapshot-only call, which refuses unless this engine's lease is current and the head has not moved, and seals it
   * as an append would. A host without the call, or a refusal, leaves the snapshot to the next commit (`sealPending`).
   */
  /** Called once native has acknowledged readiness (the host then takes writes): tries the head snapshot an opening engine could not write while the host was replaying. */
  sealAfterReady(): Promise<void> { return this.serialize(() => this.sealHead()); }
  private async sealHead() {
    if (!this.sealPending || !this.host.recordSnapshot || this.uncertainAppend || this.current.throughSeq < 1) return;
    const seq = this.current.throughSeq;
    try {
      const bytes = encodeSnapshot({ canvasId: this.canvasId, sessionId: this.options.sessionId }, seq, this.current.state, hashJson(this.current.state), this.current.initialHash, this.replayer.digest, this.replayer.capturedEntries());
      const hash = await this.host.putBlob(this.canvasId, bytes); if (hash !== hashBytes(bytes)) fail('hash', 'snapshot write differs');
      await this.host.recordSnapshot(this.canvasId, { throughSeq: seq, ref: { hash, engineVersion: ENGINE_VERSION, schemaVersion: 1, journalDigest: this.replayer.digest } });
      this.sealPending = false; this.snapshotNote = null;
    } catch (error) { this.snapshotNote = { seq, reason: String((error as Error)?.message ?? error) }; }
  }
  recover(bundle?: RecoveryBundle): Promise<void> { const copy = bundle ? structuredClone(bundle) : undefined; return this.serialize(() => this.reload(copy)); }
  private async dependencies(events = this.current.events): Promise<DependencyEnvironment> {
    const resources = new Map<string, Resource>(), actions = new Map<string, Action>();
    for (const e of events) { if (e.kind === 'resource') resources.set(e.payload.resourceId, e.payload); if (e.kind === 'action') actions.set(e.payload.actionId, e.payload); }
    const kit = this.options.resourceReader ? validateKitManifest(JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(await this.options.resourceReader('kit-manifest.json')))) : null;
    return { resources: [...resources.values()], actions: [...actions.values()], kit };
  }
  async previewRestore(input: RestoreRequest): Promise<RestorePreview> {
    const request = structuredClone(input);
    return this.serialize(async () => {
      await this.verified();
      this.requireUserCheckpoint(request.checkpointId);
      const c = this.checkpointIndex.get(request.checkpointId); if (!c) fail('identity', 'unknown checkpoint');
      const plan = await this.deriveRestore(c, request);
      this.previews.set(plan.planHash, structuredClone(plan));
      if (this.previews.size > 64) this.previews.delete(this.previews.keys().next().value!);
      return structuredClone(plan);
    });
  }
  inspectCheckpoint(id: string) {
    return this.serialize(async () => {
      await this.verified();
      this.requireUserCheckpoint(id);
      const checkpoint = this.checkpointIndex.get(id);
      if (!checkpoint) fail('identity', 'unknown checkpoint');
      const reasons = compareDependencies(checkpoint.dependencies, await this.dependencies(), this.current.state, new Set(Object.keys(checkpoint.nodes))).map(c => c.explanation);
      if (Object.hasOwn(this.current.state.nodes, checkpoint.checkpoint.scopeId)) reasons.push(...compareInheritedContext(checkpoint.dependencies.inheritedContext, inheritedContext(this.current.state, checkpoint.checkpoint.scopeId), checkpoint.nodes[checkpoint.checkpoint.scopeId]).map(c => c.explanation));
      try { await loadCheckpoint(checkpoint.checkpoint, hash => this.host.getBlob(this.canvasId, hash)); }
      catch (error) { reasons.push(`missing/corrupt retained bytes: ${String(error)}; export or explicit migration required`); }
      return structuredClone({ checkpoint: checkpoint.checkpoint, dependencies: checkpoint.dependencies, ...this.captured(checkpoint), availability: { readOnly: reasons.length > 0, reasons } });
    });
  }
  /** Screens, viewports and defaults as the checkpoint froze them. Only a checkpoint of the document root carries a declaration. */
  private captured(checkpoint: HydratedCheckpoint) {
    const scope = checkpoint.checkpoint.scopeId;
    return scope === this.options.initial.rootId ? declarationOf(checkpoint.nodes[scope], checkpoint.nodes) : declarationOf(undefined, {});
  }
  /** `checkpoint.list`: every checkpoint with its captured declaration. */
  checkpointSummaries() {
    return structuredClone(this.current.events.flatMap(e => {
      if (e.kind !== 'checkpoint.created') return [];
      const { nodes, ...checkpoint } = e.payload, hydrated = this.checkpointIndex.get(e.payload.id);
      return [{ ...checkpoint, nodeCount: Object.keys(nodes).length, ...(hydrated ? this.captured(hydrated) : declarationOf(undefined, {})) }];
    }));
  }
  /** The CURRENT state of one declared screen at one viewport as the same static page an export holds, for the attachment's edit preview. */
  staticPage(screenId: string, viewportId: string) {
    const state = this.current.state, declared = declarationOf(state.nodes[state.rootId], state.nodes);
    const screen = declared.screens.find(s => s.id === screenId), viewport = declared.viewports.find(v => v.id === viewportId);
    if (!screen || !viewport) fail('unknown_screen', `no declared screen ${screenId} at viewport ${viewportId}`);
    return { revision: state.revision, branchId: state.branchId, path: `${screen.id}@${viewport.id}.html`,
      html: renderStaticPage(state, { screenId: screen.id, viewport, title: `${screen.label} (${viewport.id})`, stylesheet: STATIC_STYLESHEET }, createRenderPlan(state)) };
  }
  /** Read-only: pages, assets and checkpoint.json of one retained checkpoint. Never touches the head, a branch or the journal. */
  exportCheckpoint(id: string, options: { player?: PlayerBundle } = {}) {
    return this.serialize(async () => {
      await this.verified();
      this.requireUserCheckpoint(id);
      const checkpoint = this.checkpointIndex.get(id);
      if (!checkpoint) fail('checkpoint_missing', `no checkpoint named ${id}`);
      return buildCheckpointExport(checkpoint, hash => this.host.getBlob(this.canvasId, hash), this.canvasId, options);
    });
  }
  private projection() { return this.replayer.projector; }
  historyView(scopeId: string) { return structuredClone(historyView(this.current.state, this.projection(), scopeId)); }
  /** How many retained checkpoints recovery left to verify (0 once `verified()` has resolved). */
  get checkpointsPending() { return this.hydrator?.pending ?? 0; }
  /**
   * The history of one scope as far as it can be read now: entries of checkpoints that are still being verified are left out, `unverified` says how many were,
   * and nothing else about the view changes. For a panel that has to draw while recovery's checkpoint verification finishes; `historyView` itself refuses instead.
   */
  historyViewPartial(scopeId: string) {
    const projection = this.projection(), hidden = new Set([...this.checkpointIndex.values()].filter(isPendingCheckpoint).map(c => c.checkpoint.id));
    if (!hidden.size) return { ...this.historyView(scopeId), unverified: 0 };
    const visible = Object.assign(Object.create(projection), { entries: new Map([...projection.entries].filter(([, entry]) => !hidden.has(entry.checkpointId))) });
    return { ...structuredClone(historyView(this.current.state, visible, scopeId)), unverified: hidden.size };
  }
  get historyScopes() { return [...new Set([...Object.keys(this.current.state.nodes), ...[...this.checkpointIndex.values()].flatMap(c => Object.keys(c.checkpoint.nodes))])]; }
  private async captureHistory(state: DocumentState, eventId: string, purpose: string) {
    const environment = await this.dependencies();
    const result = captureCheckpoint(state, state.rootId, { id: `history-${hashJson({ eventId, purpose })}`, label: `${purpose} ${eventId}`,
      parentCheckpointId: null, seq: this.lastSeq + 1, dependencies: captureDependencies(state, state.rootId, environment), interaction: null });
    const kit = environment.kit ? await captureKitResources(environment.kit, this.options.resourceReader!) : null;
    return { ...result, blobs: [...result.blobs, ...(kit?.blobs.map(b => ({ hash: b.pin.blobHash, bytes: b.bytes })) ?? [])] };
  }
  private async historySource(request: HistoryRequest) {
    const projection = this.projection();
    if (request.expectedRevision !== this.current.state.revision) fail('stale', 'history revision changed; refresh comparison');
    if (request.direction === 'undo') {
      const event = projection.undos.get(request.scopeId);
      if (!event || request.targetId && request.targetId !== event.eventId) fail('history', 'undo target is no longer current');
      const meta = event.kind === 'history.applied' ? event.payload : event.kind === 'restore.applied' ? event.payload.lineage : null;
      if (!meta) fail('history', 'undo before-image unavailable');
      return { source: this.checkpointIndex.get(meta.before.id)!, cursorId: meta.beforeCursorId, blobs: [] as BlobWrite[], embedded: false };
    }
    if (request.direction === 'branch') {
      const branch = request.targetId ? projection.branches.get(request.targetId) : undefined;
      if (!branch) fail('branch', 'select an explicit retained branch');
      const target = this.replayer.stateAt(branch.tipRevision);
      if (!target) fail('branch', 'retained branch tip is unavailable');
      const captured = await this.captureHistory(target, request.eventId, 'Branch source');
      return { source: captured.hydrated, cursorId: null, blobs: captured.blobs, embedded: true };
    }
    const selected = selectHistoryTarget(this.current.state, projection, request);
    if (selected.synthetic) {
      const target = this.replayer.stateAt(selected.revision);
      if (!target) fail('history', 'retained edit revision unavailable');
      const captured = await this.captureHistory(target, request.eventId, 'Edit source');
      return { source: captured.hydrated, cursorId: selected.id, blobs: captured.blobs, embedded: true };
    }
    return { source: this.checkpointIndex.get(selected.checkpointId)!, cursorId: selected.id, blobs: [] as BlobWrite[], embedded: false };
  }
  private async deriveHistory(request: HistoryRequest) {
    const selected = await this.historySource(request);
    const restore = Object.hasOwn(selected.source.nodes, request.scopeId) ? await this.deriveRestore(selected.source, {
      eventId: request.eventId, actorId: request.actorId, checkpointId: selected.source.checkpoint.id, scopeId: request.scopeId,
      expectedRevision: request.expectedRevision, expectedScopeHash: Object.hasOwn(this.current.state.nodes, request.scopeId) ? hashScope(this.current.state, request.scopeId) : hashJson(null),
      statePolicy: request.statePolicy, insertion: request.insertion }, selected.blobs) : undefined;
    const plan = planHistory(this.current.state, selected.source, request, selected.cursorId, await this.dependencies(), restore, this.replayer.rollbackRetention(selected.source));
    if (!plan.conflicts.length) this.options.preflight?.(applyHistory(this.current.state, selected.source, plan));
    return { ...selected, plan };
  }
  previewHistory(input: HistoryRequest): Promise<HistoryPlan> {
    const request = historyRequestSchema.parse(structuredClone(input));
    return this.serialize(async () => {
      await this.verified();
      const selected = await this.deriveHistory(request);
      this.historyPreviews.set(selected.plan.planHash, selected);
      if (this.historyPreviews.size > 64) this.historyPreviews.delete(this.historyPreviews.keys().next().value!);
      return structuredClone(selected.plan);
    });
  }
  historyComparison(planHash: string) {
    const selected = this.historyPreviews.get(planHash); if (!selected) fail('stale', 'comparison expired; refresh');
    return { before: this.state, after: selected.plan.conflicts.length ? null : applyHistory(this.current.state, selected.source, selected.plan) };
  }
  private async deriveRestore(c: HydratedCheckpoint, request: RestoreRequest, ephemeral: BlobWrite[] = []): Promise<RestorePreview> {
    const retention = this.replayer.rollbackRetention(c);
    let plan = planRestore(this.current.state, c, request, await this.dependencies(), [], 2, retention);
    try { const pending = new Map(ephemeral.map(b => [b.hash, b.bytes])); await loadCheckpoint(c.checkpoint, async hash => pending.get(hash) ?? await this.host.getBlob(this.canvasId, hash)); }
    catch (error) { plan.conflicts.push({ code: 'dependency', nodeIds: [], explanation: `missing/corrupt checkpoint resource: ${String(error)}; read-only/export or explicit migration required` }); }
    if (!plan.conflicts.length) {
      const candidate = applyRestore(this.current.state, c, plan);
      try {
        this.options.preflight?.(candidate);
        if (this.options.previewInteraction) {
          const discards = await this.options.previewInteraction(this.current.state.revision, candidate, request.scopeId, plan.interaction);
          plan = planRestore(this.current.state, c, request, await this.dependencies(), discards, 2, retention);
        }
      } catch (error) { plan.conflicts.push({ code: 'stale', nodeIds: [request.scopeId], explanation: `preview unavailable: ${String(error)}; preview again after the rendered revision catches up` }); }
    }
    return sealRestorePlan(plan);
  }
  restorePresentation(eventId: string) {
    const event = this.eventIndex.get(eventId);
    return event?.kind === 'restore.applied' || event?.kind === 'history.applied' ? structuredClone({ scopeId: event.scopeId, statePolicy: event.originalIntent.request.statePolicy, interaction: event.kind === 'restore.applied' ? event.payload.plan.interaction : event.payload.plan.restore?.interaction ?? null }) : null;
  }
  presentationUpdates(appliedRevision: string | null) {
    if (appliedRevision === this.current.state.revision) return [];
    if (appliedRevision === null) return [{ state: this.state, presentation: null }];
    // Ordinary streaming is one revision behind: use the already validated head rather
    // than replaying an ever-growing journal for every render. Replay is catch-up only.
    for (let index = this.current.events.length - 1; index >= 0; index--) {
      const event = this.current.events[index];
      if (event.kind !== 'mutation' && event.kind !== 'restore.applied' && event.kind !== 'history.applied' && event.kind !== 'branch.forked') continue;
      if (event.baseRevision === appliedRevision) return [{ state: this.state, presentation: this.restorePresentation(event.eventId) }];
      break;
    }
    const steps = this.replayer.after(appliedRevision);
    if (!steps) fail('revision', 'applied preview revision is not in committed history');
    return steps.flatMap(({ state, event }) => event.kind !== 'mutation' && event.kind !== 'restore.applied' && event.kind !== 'history.applied' && event.kind !== 'branch.forked' ? []
      : [{ state: structuredClone(state), presentation: this.restorePresentation(event.eventId) }]);
  }
  async submit(input: EngineCommand, deliveryIntent?: string): Promise<CommitAck> {
    const command = engineCommandSchema.parse(structuredClone(input));
    return this.serialize(() => this.commit(command, async () => {
      if (!('kind' in command)) {
        const event = prepareMutation(this.current.state, command, { canvasId: this.canvasId, sessionId: this.options.sessionId });
        const projection = this.projection();
        if (event.kind === 'mutation') { const edits = scopedEditEntries(this.current.state, reduce(this.current.state, command), projection); if (edits.length) event.scopedEdits = edits; }
        if (event.kind === 'mutation' && projection.needsFork) event.fork = forkRecord(this.current.state, command.eventId, [...projection.provenance.values()].at(-1)?.checkpointId ?? null, 'Edit after restore');
        if (event.kind === 'mutation' && (event.fork || event.scopedEdits)) { event.lineageVersion = 2; event.revision = bindEditRevision(event.revision, event.fork, event.scopedEdits, 2); }
        return { event };
      }
      const state = this.current.state;
      const common = { schemaVersion: 1, canvasId: this.canvasId, sessionId: this.options.sessionId, documentId: state.documentId,
        branchId: state.branchId, baseRevision: state.revision, revision: state.revision };
      if (command.kind === 'annotation.create' || command.kind === 'annotation.reply' || command.kind === 'annotation.resolve' || command.kind === 'annotation.reopen') {
        const payload = changeAnnotation(this.threads(), command, command.kind === 'annotation.create' ? this.subject(command.subjectRevision) : undefined);
        return { event: pendingEventSchema.parse({ ...common, kind: 'annotation.changed', eventId: command.eventId, actorId: command.actorId, scopeId: payload.nodeId, transactionId: command.eventId, originalIntent: command, payload }),
          blobRefs: payload.fallback.cropHash ? [payload.fallback.cropHash] : [] };
      }
      if (command.kind === 'feedback.send') {
        const bytes = contextBytes(command.context);
        if (hashBytes(bytes) !== command.descriptor.contextHash) fail('feedback-context', 'context bytes changed');
        if (command.context.action !== undefined && command.context.action !== command.descriptor.action) fail('feedback-context', 'context action differs from descriptor');
        const named = command.context.checkpointId; if (named) this.requireUserCheckpoint(named);
        const retained = named ? this.checkpointIndex.get(named) : undefined;
        if (named && retained?.checkpoint.revision !== command.context.subjectRevision) fail('feedback-context', 'context names a checkpoint that is not of its subject revision');
        return { event: pendingEventSchema.parse({ ...common, kind: 'feedback.sent', eventId: command.eventId, actorId: command.actorId, scopeId: state.rootId, transactionId: command.eventId, originalIntent: command, payload: command.descriptor }),
          blobs: [{ hash: command.descriptor.contextHash, bytes }], blobRefs: [command.descriptor.contextHash, ...feedbackBlobRefs(command.context)], deliveries: [command.descriptor] };
      }
      if (command.kind === 'branch.fork') {
        if (command.expectedRevision !== state.revision) fail('stale', 'fork revision changed');
        if (this.projection().branches.has(command.branchId)) fail('branch', 'branch ID already retained');
        const branch = { id: command.branchId, parentBranchId: state.branchId, forkRevision: state.revision, sourceCheckpointId: null, label: command.label };
        return { event: pendingEventSchema.parse({ ...common, kind: 'branch.forked', eventId: command.eventId, actorId: command.actorId, scopeId: state.rootId, transactionId: command.eventId, revision: forkRevision(state, branch), originalIntent: command, payload: branch }) };
      }
      if (command.kind === 'history.apply') {
        const cached = this.historyPreviews.get(command.planHash);
        if (!cached || hashJson(cached.plan.request) !== hashJson(command.request)) fail('stale', 'comparison expired; refresh before Apply');
        const selected = await this.deriveHistory(command.request);
        if (selected.plan.conflicts.length) fail('restore-conflict', JSON.stringify(selected.plan.conflicts));
        if (selected.plan.planHash !== command.planHash) fail('stale', 'history comparison changed; refresh before Apply');
        const before = await this.captureHistory(state, command.request.eventId, 'Before restore'), next = applyHistory(state, selected.source, selected.plan);
        const branch = forkRecord(state, command.request.eventId, selected.source.checkpoint.id, 'Restore');
        return { event: pendingEventSchema.parse({ ...common, revision: next.revision, kind: 'history.applied', eventId: command.request.eventId, actorId: command.request.actorId, scopeId: command.request.scopeId, transactionId: command.request.eventId, originalIntent: command,
          payload: { plan: selected.plan, sourceCheckpointId: selected.source.checkpoint.id, source: selected.embedded ? selected.source.checkpoint : null, branch, before: before.checkpoint, beforeCursorId: this.projection().cursors.get(command.request.scopeId) ?? null, previousEntryId: this.history.filter(h => h.scopeId === command.request.scopeId).at(-1)?.id ?? null } }),
          checkpoints: [before.hydrated, ...(selected.embedded ? [selected.source] : [])], blobs: [...before.blobs, ...selected.blobs] };
      }
      if (command.kind === 'checkpoint.create') {
        if (command.expectedRevision !== state.revision) fail('stale', 'checkpoint authored revision changed');
        if (command.expectedBranchId !== undefined && command.expectedBranchId !== state.branchId) fail('branch', 'checkpoint branch differs from the branch the caller is looking at');
        if (this.checkpointIndex.has(command.checkpointId)) fail('identity', 'checkpoint ID already exists');
        this.options.preflight?.(state);
        if (command.parentCheckpointId) {
          this.requireUserCheckpoint(command.parentCheckpointId);
          const parent = this.checkpointIndex.get(command.parentCheckpointId);
          if (!parent || parent.checkpoint.scopeId === command.scopeId || !Object.hasOwn(parent.nodes, command.scopeId)) fail('identity', 'grouping checkpoint must be an ancestor containing the selected scope');
        }
        const environment = await this.dependencies();
        const captured = environment.kit ? await captureKitResources(environment.kit, this.options.resourceReader!) : null;
        if (command.capture && !this.options.captureInteraction) fail('capture', 'renderer capture adapter unavailable');
        const interaction = command.capture ? await this.options.captureInteraction!(state.revision, command.scopeId) : null;
        const dependencies = captureDependencies(state, command.scopeId, environment);
        for (const resource of dependencies.resources) if (resource.blobHash) {
          const bytes = await this.host.getBlob(this.canvasId, resource.blobHash);
          if (hashBytes(bytes) !== resource.blobHash || bytes.length !== resource.byteLength) fail('dependency', 'missing/corrupt resource bytes');
        }
        const prepared = captureCheckpoint(state, command.scopeId, { id: command.checkpointId, label: command.label, parentCheckpointId: command.parentCheckpointId,
          seq: this.lastSeq + 1, dependencies, interaction });
        return { event: pendingEventSchema.parse({ ...common, kind: 'checkpoint.created', eventId: command.eventId, actorId: command.actorId, scopeId: command.scopeId, transactionId: command.eventId,
          originalIntent: command, payload: prepared.checkpoint }), checkpoint: prepared.hydrated, blobs: [...prepared.blobs, ...(captured?.blobs.map(b => ({ hash: b.pin.blobHash, bytes: b.bytes })) ?? [])] };
      }
      const previous = this.previews.get(command.planHash);
      if (!previous || hashJson(previous.request) !== hashJson(command.request)) fail('stale', 'comparison expired or request differs; refresh before Apply');
      this.requireUserCheckpoint(command.request.checkpointId);
      const c = this.checkpointIndex.get(command.request.checkpointId); if (!c) fail('identity', 'unknown checkpoint');
      const plan = await this.deriveRestore(c, command.request);
      if (plan.conflicts.length) fail('restore-conflict', JSON.stringify(plan.conflicts));
      if (plan.planHash !== command.planHash) fail('stale', 'restore plan changed; preview again');
      const next = applyRestore(state, c, plan);
      const before = await this.captureHistory(state, command.request.eventId, 'Before restore');
      const lineage = { revisionPolicy: 'fork-bound-v1' as const, branch: forkRecord(state, command.request.eventId, c.checkpoint.id, 'Restore'), before: before.checkpoint, beforeCursorId: this.projection().cursors.get(command.request.scopeId) ?? null };
      next.revision = hashJson({ authoredRevision: next.revision, branch: lineage.branch });
      return { checkpoints: [before.hydrated], blobs: before.blobs, event: pendingEventSchema.parse({ ...common, revision: next.revision, kind: 'restore.applied', eventId: command.request.eventId, actorId: command.request.actorId,
        scopeId: command.request.scopeId, transactionId: command.request.eventId, originalIntent: command,
        payload: { plan, lineage, sourceCheckpointId: c.checkpoint.id, previousEntryId: this.history.filter(h => h.scopeId === command.request.scopeId).at(-1)?.id ?? null } }) };
    }, deliveryIntent));
  }
  async submitEvent(input: PendingEnvelope): Promise<CommitAck> {
    const event = pendingEventSchema.parse(structuredClone(input));
    if (event.canvasId !== this.canvasId || event.sessionId !== this.options.sessionId || event.documentId !== this.options.initial.documentId) fail('identity', 'foreign event');
    if (event.kind === 'mutation') return this.submit(event.payload);
    if (event.kind === 'checkpoint.created' || event.kind === 'restore.applied' || event.kind === 'history.applied' || event.kind === 'branch.forked' || event.kind === 'annotation.changed' || event.kind === 'feedback.sent') return this.submit(event.originalIntent);
    return this.submitMetadata(metadataCommandSchema.parse(originalCommand(event)));
  }
  async submitMetadata(input: MetadataCommand): Promise<CommitAck> {
    const command = metadataCommandSchema.parse(structuredClone(input));
    return this.serialize(() => this.commit(command, async () => {
      if (command.kind === 'resource' || command.kind === 'action') {
        const registered = new Map<string, Resource | Action>();
        for (const previous of this.current.events) if (previous.kind === 'resource' || previous.kind === 'action') registerDependency(registered, previous.payload);
        registerDependency(registered, command.payload);
        if (command.kind === 'resource' && command.payload.blobHash) {
          const bytes = await this.host.getBlob(this.canvasId, command.payload.blobHash);
          if (hashBytes(bytes) !== command.payload.blobHash || bytes.length !== command.payload.byteLength) fail('hash', 'registered resource bytes differ');
        }
      }
      return { event: pendingEventSchema.parse({ ...command, schemaVersion: 1, canvasId: this.canvasId, sessionId: this.options.sessionId,
        documentId: this.current.state.documentId, branchId: this.current.state.branchId, baseRevision: this.current.state.revision, revision: this.current.state.revision }) };
    }));
  }
  private async commit(command: EngineCommand | MetadataCommand, prepare: () => Promise<Prepared>, deliveryIntent?: string): Promise<CommitAck> {
    // An append failure can mean a lost durable acknowledgment. Reload before any
    // fresh planning/capture so the original retry reaches native dedup first.
    if (this.uncertainAppend) {
      const seq = this.lastSeq, previews = this.previews, historyPreviews = this.historyPreviews;
      this.previews = new Map(); this.historyPreviews = new Map();
      await this.reload(); this.uncertainAppend = false;
      if (seq === this.lastSeq) { this.previews = previews; this.historyPreviews = historyPreviews; }
    }
    if ('kind' in command && (command.kind === 'checkpoint.create' || command.kind === 'restore.apply' || command.kind === 'history.apply')) await this.verified();
    const requestId = 'kind' in command && (command.kind === 'restore.apply' || command.kind === 'history.apply') ? command.request.eventId : command.eventId;
    const requestHash = hashJson(command), known = this.requestIndex.get(requestId);
    if (known && known.requestHash !== requestHash) fail('duplicate', 'request ID reused');
    // Known retries bypass stale planning/capture but still cross native authorization.
    if (!known && this.readOnlyReasons.length) fail('missing-version', this.readOnlyReasons.join('; '));
    const prepared = known ? undefined : await prepare(), event = prepared?.event;
    let snapshot = null, candidate: EngineSnapshot | undefined, committedEvent: EventEnvelope | undefined, requestRecord: RequestRecord | undefined;
    const checkpoints = new Map(this.checkpointIndex); if (prepared?.checkpoint) checkpoints.set(prepared.checkpoint.checkpoint.id, prepared.checkpoint);
    for (const c of prepared?.checkpoints ?? []) checkpoints.set(c.checkpoint.id, c);
    let blobRefs = prepared?.checkpoint ? checkpointBlobRefs(prepared.checkpoint)
      : event?.kind === 'restore.applied' ? checkpointBlobRefs(checkpoints.get(event.payload.sourceCheckpointId)!)
        : event?.kind === 'resource' && event.payload.blobHash ? [event.payload.blobHash] : [];
    blobRefs = [...new Set([...blobRefs, ...(prepared?.blobRefs ?? []), ...(prepared?.checkpoints ?? []).flatMap(checkpointBlobRefs), ...(event?.kind === 'history.applied' ? checkpointBlobRefs(checkpoints.get(event.payload.sourceCheckpointId)!) : [])])];
    // A blob an acknowledged checkpoint already names is durably retained (native references are insert-or-ignore and never pruned),
    // so a restore names only the blobs storage has not seen: its before-image's new ones, not the whole target again.
    if (blobRefs.length) { await this.verified(); const retained = this.retainedBlobRefs(); blobRefs = blobRefs.filter(hash => !retained.has(hash)); }
    // One commit names a bounded number of blobs, which native storage also enforces. Refuse here, before any write.
    if (blobRefs.length > MAX_APPEND_BLOB_REFS) fail('bounds', `this command references ${blobRefs.length} blobs; one commit may reference at most ${MAX_APPEND_BLOB_REFS}`);
    let trial: Replayer | undefined;
    if (event) {
      if (event.canvasId !== this.canvasId || event.sessionId !== this.options.sessionId || event.documentId !== this.current.state.documentId || event.baseRevision !== this.current.state.revision || event.branchId !== this.current.state.branchId) fail('identity', 'event does not describe current canvas');
      const nextSeq = this.current.throughSeq + 1, record = { ...event, seq: nextSeq };
      // Validated against a cheap fork of the already-validated journal: a command never replays history from genesis,
      // and the fork replaces the live replayer only after storage acknowledges it.
      trial = this.replayer.fork(checkpoints);
      trial.apply(record);
      committedEvent = trial.events.at(-1)!;
      requestRecord = { requestId, requestHash, ack: { firstSeq: nextSeq, lastSeq: nextSeq, duplicate: false } };
      candidate = { ...this.current, state: trial.state, throughSeq: nextSeq };
      const interval = this.options.snapshotEvery ?? 100;
      if (!Number.isSafeInteger(interval) || interval < 1) fail('bounds', 'invalid snapshot interval');
      // Every semantic check finishes before the first storage write.
      for (const b of prepared?.blobs ?? []) if (hashBytes(b.bytes) !== b.hash || await this.host.putBlob(this.canvasId, b.bytes) !== b.hash) fail('hash', 'checkpoint/resource write differs');
      if (nextSeq % interval === 0 || this.sealPending) {
        // A snapshot is an optimization over the journal in storage, so failing to write one is recorded and skipped,
        // never a refusal of an otherwise valid command. It holds the head state and a digest of the journal, not the journal.
        try {
          const bytes = encodeSnapshot({ canvasId: this.canvasId, sessionId: this.options.sessionId }, nextSeq, candidate.state, hashJson(candidate.state), candidate.initialHash, trial.digest, trial.capturedEntries());
          const hash = await this.host.putBlob(this.canvasId, bytes); if (hash !== hashBytes(bytes)) fail('hash', 'snapshot write differs');
          snapshot = { hash, engineVersion: ENGINE_VERSION, schemaVersion: 1 as const, journalDigest: trial.digest }; this.snapshotNote = null;
        } catch (error) { snapshot = null; this.snapshotNote = { seq: nextSeq, reason: String((error as Error)?.message ?? error) }; }
      }
    }
    const previous = this.eventIndex.get(requestId)!;
    const body = event ?? (({ seq: _, ...rest }) => rest)(previous);
    let ack: CommitAck;
    try { ack = commitAckSchema.parse(await this.host.append({ canvasId: this.canvasId, lease: this.options.lease, requestId, command, requestHash,
      expectedSeq: this.current.throughSeq, events: [{ body }], snapshot, blobRefs, deliveries: prepared?.deliveries ?? [], ...(deliveryIntent ? { deliveryIntents: [deliveryIntent] } : {}) })); } catch (error) { this.uncertainAppend = true; throw error; }
    if (ack.duplicate) { await this.reload(); return ack; }
    if (known || ack.firstSeq !== this.current.throughSeq + 1 || ack.lastSeq !== ack.firstSeq) fail('sequence', 'invalid storage acknowledgment');
    candidate!.requests.push(requestRecord!);
    this.requestIndex.set(requestId, requestRecord!); this.eventIndex.set(requestId, committedEvent!); this.checkpointIndex = checkpoints;
    this.replayer = trial!; this.current = { ...candidate!, events: trial!.events };
    if (snapshot) this.sealPending = false;
    return ack;
  }
  /** Writes the compact head snapshot blob now and returns its hash. It does not enter the journal or the native snapshot table. */
  snapshot(): Promise<string> { return this.serialize(async () => {
    const bytes = encodeSnapshot({ canvasId: this.canvasId, sessionId: this.options.sessionId }, this.current.throughSeq, this.current.state, hashJson(this.current.state), this.current.initialHash, this.replayer.digest, this.replayer.capturedEntries());
    const hash = await this.host.putBlob(this.canvasId, bytes);
    if (hash !== hashBytes(bytes)) fail('hash', 'snapshot write differs'); return hash;
  }); }
}
