import { engineCommandSchema, commitAckSchema, ENGINE_VERSION } from './protocol.ts';
import type { CanvasHost, EngineLease, EngineCommand, DocumentState, CommitAck, Json, RecoveryBundle, RestoreRequest, InteractionSnapshot, Resource, Action } from './protocol.ts';
import { prepareMutation, pendingEventSchema, replay } from './events.ts';
import type { PendingEnvelope, EventEnvelope } from './events.ts';
import { fail } from './model.ts';
import { hashJson } from './hash.ts';
import { recoverCanvas, metadataCommandSchema, originalCommand } from './recovery.ts';
import type { EngineSnapshot, MetadataCommand, RequestRecord } from './recovery.ts';
import { hashBytes } from '../host/storage.ts';
import { captureCheckpoint, loadCheckpoint, checkpointBlobRefs } from './checkpoints.ts';
import type { HydratedCheckpoint, BlobWrite } from './checkpoints.ts';
import { captureDependencies, compareDependencies, registerDependency, inheritedContext, compareInheritedContext } from './dependencies.ts';
import type { DependencyEnvironment } from './dependencies.ts';
import { planRestore, applyRestore, sealRestorePlan } from './restore.ts';
import type { RestorePreview } from './restore.ts';
import { captureKitResources, validateKitManifest } from '../kit/resources.ts';

export type EngineOptions = {
  lease: EngineLease; initial: DocumentState; sessionId: string; snapshotEvery?: number;
  resourceReader?: (file: string) => Promise<Uint8Array>;
  captureInteraction?: (revision: string, scopeId: string) => Promise<InteractionSnapshot>;
  preflight?: (state: DocumentState) => void;
  previewInteraction?: (revision: string, state: DocumentState, scopeId: string, interaction: InteractionSnapshot | null) => Promise<RestorePreview['discardedState']>;
};
type Prepared = { event: PendingEnvelope; blobs?: BlobWrite[]; checkpoint?: HydratedCheckpoint; };
export class CanvasEngine {
  private current!: EngineSnapshot;
  private requestIndex = new Map<string, RequestRecord>();
  private eventIndex = new Map<string, EventEnvelope>();
  private checkpointIndex = new Map<string, HydratedCheckpoint>();
  private previews = new Map<string, RestorePreview>();
  private readOnlyReasons: string[] = [];
  private recoveredCaptures: InteractionSnapshot[] = [];
  private queue: Promise<unknown> = Promise.resolve();
  private host: CanvasHost;
  private canvasId: string;
  private options: EngineOptions;
  private constructor(host: CanvasHost, canvasId: string, options: EngineOptions) { this.host = host; this.canvasId = canvasId; this.options = options; }
  static async open(host: CanvasHost, canvasId: string, options: EngineOptions) {
    const engine = new CanvasEngine(host, canvasId, { ...options, lease: structuredClone(options.lease), initial: structuredClone(options.initial) });
    await engine.recover(); return engine;
  }
  get state(): DocumentState { return structuredClone(this.current.state); }
  get lastSeq(): number { return this.current.throughSeq; }
  get renderStatus() { return { readOnly: this.readOnlyReasons.length > 0, reasons: [...this.readOnlyReasons] }; }
  get recoveredInteractions() { return structuredClone(this.recoveredCaptures); }
  get checkpoints() { return structuredClone([...this.checkpointIndex.values()].map(c => c.checkpoint)); }
  get history() { return this.current.events.flatMap(e => e.kind === 'restore.applied' ? [{ id: e.eventId, scopeId: e.scopeId, previousEntryId: e.payload.previousEntryId, sourceCheckpointId: e.payload.sourceCheckpointId, resultingRevision: e.revision }] : []); }
  private serialize<T>(work: () => Promise<T>): Promise<T> { const next = this.queue.then(work); this.queue = next.catch(() => {}); return next; }
  private async reload(bundle?: RecoveryBundle) {
    const next = await recoverCanvas(this.host, this.canvasId, this.options.lease, this.options.initial, this.options.sessionId, bundle);
    const checkpoints = new Map<string, HydratedCheckpoint>();
    for (const e of next.events) if (e.kind === 'checkpoint.created') checkpoints.set(e.payload.id, await loadCheckpoint(e.payload, hash => this.host.getBlob(this.canvasId, hash)));
    const pinned = [...next.events].reverse().find(e => e.kind === 'checkpoint.created' || e.kind === 'restore.applied');
    const kit = pinned?.kind === 'checkpoint.created' ? checkpoints.get(pinned.payload.id)!.dependencies.kit : pinned?.kind === 'restore.applied' ? pinned.payload.plan.dependencyResolution.kit : null;
    const readOnlyReasons = kit ? compareDependencies({ resources: [], actions: [], kit, nodeReferences: [] }, await this.dependencies(next.events), next.state, new Set()).map(c => c.explanation) : [];
    const captures = replay(this.options.initial, next.events, 0, { canvasId: this.canvasId, sessionId: this.options.sessionId }, checkpoints).capturedInteractions;
    this.current = next; this.checkpointIndex = checkpoints; this.readOnlyReasons = readOnlyReasons; this.recoveredCaptures = captures;
    this.requestIndex = new Map(next.requests.map(r => [r.requestId, r])); this.eventIndex = new Map(next.events.map(e => [e.eventId, e])); this.previews.clear();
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
      const c = this.checkpointIndex.get(request.checkpointId); if (!c) fail('identity', 'unknown checkpoint');
      const plan = await this.deriveRestore(c, request);
      this.previews.set(plan.planHash, structuredClone(plan));
      if (this.previews.size > 64) this.previews.delete(this.previews.keys().next().value!);
      return structuredClone(plan);
    });
  }
  inspectCheckpoint(id: string) {
    return this.serialize(async () => {
      const checkpoint = this.checkpointIndex.get(id);
      if (!checkpoint) fail('identity', 'unknown checkpoint');
      const reasons = compareDependencies(checkpoint.dependencies, await this.dependencies(), this.current.state, new Set(Object.keys(checkpoint.nodes))).map(c => c.explanation);
      if (Object.hasOwn(this.current.state.nodes, checkpoint.checkpoint.scopeId)) reasons.push(...compareInheritedContext(checkpoint.dependencies.inheritedContext, inheritedContext(this.current.state, checkpoint.checkpoint.scopeId), checkpoint.nodes[checkpoint.checkpoint.scopeId]).map(c => c.explanation));
      try { await loadCheckpoint(checkpoint.checkpoint, hash => this.host.getBlob(this.canvasId, hash)); }
      catch (error) { reasons.push(`missing/corrupt retained bytes: ${String(error)}; export or explicit migration required`); }
      return structuredClone({ checkpoint: checkpoint.checkpoint, dependencies: checkpoint.dependencies, availability: { readOnly: reasons.length > 0, reasons } });
    });
  }
  private async deriveRestore(c: HydratedCheckpoint, request: RestoreRequest): Promise<RestorePreview> {
    let plan = planRestore(this.current.state, c, request, await this.dependencies());
    try { await loadCheckpoint(c.checkpoint, hash => this.host.getBlob(this.canvasId, hash)); }
    catch (error) { plan.conflicts.push({ code: 'dependency', nodeIds: [], explanation: `missing/corrupt checkpoint resource: ${String(error)}; read-only/export or explicit migration required` }); }
    if (!plan.conflicts.length) {
      const candidate = applyRestore(this.current.state, c, plan);
      try {
        this.options.preflight?.(candidate);
        if (this.options.previewInteraction) {
          const discards = await this.options.previewInteraction(this.current.state.revision, candidate, request.scopeId, plan.interaction);
          plan = planRestore(this.current.state, c, request, await this.dependencies(), discards);
        }
      } catch (error) { plan.conflicts.push({ code: 'stale', nodeIds: [request.scopeId], explanation: `preview unavailable: ${String(error)}; preview again after the rendered revision catches up` }); }
    }
    return sealRestorePlan(plan);
  }
  restorePresentation(eventId: string) {
    const event = this.eventIndex.get(eventId);
    return event?.kind === 'restore.applied' ? structuredClone({ scopeId: event.scopeId, statePolicy: event.originalIntent.request.statePolicy, interaction: event.payload.plan.interaction }) : null;
  }
  presentationUpdates(appliedRevision: string | null) {
    if (appliedRevision === this.current.state.revision) return [];
    if (appliedRevision === null) return [{ state: this.state, presentation: null }];
    // Ordinary streaming is one revision behind: use the already validated head rather
    // than replaying an ever-growing journal for every render. Replay is catch-up only.
    for (let index = this.current.events.length - 1; index >= 0; index--) {
      const event = this.current.events[index];
      if (event.kind !== 'mutation' && event.kind !== 'restore.applied') continue;
      if (event.baseRevision === appliedRevision) return [{ state: this.state, presentation: this.restorePresentation(event.eventId) }];
      break;
    }
    const updates: { state: DocumentState; presentation: ReturnType<CanvasEngine['restorePresentation']> }[] = [];
    let found = appliedRevision === this.options.initial.revision;
    replay(this.options.initial, this.current.events, 0, { canvasId: this.canvasId, sessionId: this.options.sessionId }, this.checkpointIndex, (state, event) => {
      if (event.kind !== 'mutation' && event.kind !== 'restore.applied') return;
      if (found) updates.push({ state: structuredClone(state), presentation: this.restorePresentation(event.eventId) });
      if (state.revision === appliedRevision) found = true;
    });
    if (!found) fail('revision', 'applied preview revision is not in committed history');
    return updates;
  }
  async submit(input: EngineCommand): Promise<CommitAck> {
    const command = engineCommandSchema.parse(structuredClone(input));
    return this.serialize(() => this.commit(command, async () => {
      if (!('kind' in command)) return { event: prepareMutation(this.current.state, command, { canvasId: this.canvasId, sessionId: this.options.sessionId }) };
      const state = this.current.state;
      const common = { schemaVersion: 1, canvasId: this.canvasId, sessionId: this.options.sessionId, documentId: state.documentId,
        branchId: state.branchId, baseRevision: state.revision, revision: state.revision };
      if (command.kind === 'checkpoint.create') {
        if (command.expectedRevision !== state.revision) fail('stale', 'checkpoint authored revision changed');
        if (this.checkpointIndex.has(command.checkpointId)) fail('identity', 'checkpoint ID already exists');
        this.options.preflight?.(state);
        if (command.parentCheckpointId) {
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
      if (!previous || hashJson(previous.request) !== hashJson(command.request)) fail('preview', 'preview this exact restore request before apply');
      const c = this.checkpointIndex.get(command.request.checkpointId); if (!c) fail('identity', 'unknown checkpoint');
      const plan = await this.deriveRestore(c, command.request);
      if (plan.conflicts.length) fail('restore-conflict', JSON.stringify(plan.conflicts));
      if (plan.planHash !== command.planHash) fail('stale', 'restore plan changed; preview again');
      const next = applyRestore(state, c, plan);
      return { event: pendingEventSchema.parse({ ...common, revision: next.revision, kind: 'restore.applied', eventId: command.request.eventId, actorId: command.request.actorId,
        scopeId: command.request.scopeId, transactionId: command.request.eventId, originalIntent: command,
        payload: { plan, sourceCheckpointId: c.checkpoint.id, previousEntryId: this.history.filter(h => h.scopeId === command.request.scopeId).at(-1)?.id ?? null } }) };
    }));
  }
  async submitEvent(input: PendingEnvelope): Promise<CommitAck> {
    const event = pendingEventSchema.parse(structuredClone(input));
    if (event.canvasId !== this.canvasId || event.sessionId !== this.options.sessionId || event.documentId !== this.options.initial.documentId) fail('identity', 'foreign event');
    if (event.kind === 'mutation') return this.submit(event.payload);
    if (event.kind === 'checkpoint.created' || event.kind === 'restore.applied') return this.submit(event.originalIntent);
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
  private async commit(command: EngineCommand | MetadataCommand, prepare: () => Promise<Prepared>): Promise<CommitAck> {
    const requestId = 'kind' in command && command.kind === 'restore.apply' ? command.request.eventId : command.eventId;
    const requestHash = hashJson(command), known = this.requestIndex.get(requestId);
    if (known && known.requestHash !== requestHash) fail('duplicate', 'request ID reused');
    // Known retries bypass stale planning/capture but still cross native authorization.
    if (!known && this.readOnlyReasons.length) fail('missing-version', this.readOnlyReasons.join('; '));
    const prepared = known ? undefined : await prepare(), event = prepared?.event;
    let snapshot = null, candidate: EngineSnapshot | undefined, committedEvent: EventEnvelope | undefined, requestRecord: RequestRecord | undefined;
    const checkpoints = new Map(this.checkpointIndex); if (prepared?.checkpoint) checkpoints.set(prepared.checkpoint.checkpoint.id, prepared.checkpoint);
    let blobRefs = prepared?.checkpoint ? checkpointBlobRefs(prepared.checkpoint)
      : event?.kind === 'restore.applied' ? checkpointBlobRefs(checkpoints.get(event.payload.sourceCheckpointId)!)
        : event?.kind === 'resource' && event.payload.blobHash ? [event.payload.blobHash] : [];
    if (event) {
      if (event.canvasId !== this.canvasId || event.sessionId !== this.options.sessionId || event.documentId !== this.current.state.documentId || event.baseRevision !== this.current.state.revision || event.branchId !== this.current.state.branchId) fail('identity', 'event does not describe current canvas');
      const nextSeq = this.current.throughSeq + 1, record = { ...event, seq: nextSeq };
      const validated = event.kind === 'checkpoint.created' || event.kind === 'restore.applied'
        ? replay(this.options.initial, [...this.current.events, record], 0, { canvasId: this.canvasId, sessionId: this.options.sessionId }, checkpoints)
        : replay(this.current.state, [record], this.current.throughSeq, { canvasId: this.canvasId, sessionId: this.options.sessionId });
      committedEvent = validated.events.at(-1)!;
      requestRecord = { requestId, requestHash, ack: { firstSeq: nextSeq, lastSeq: nextSeq, duplicate: false } };
      candidate = { ...this.current, state: validated.state, stateHash: hashJson(validated.state), throughSeq: nextSeq };
      const interval = this.options.snapshotEvery ?? 100;
      if (!Number.isSafeInteger(interval) || interval < 1) fail('bounds', 'invalid snapshot interval');
      // Every semantic check finishes before the first storage write.
      for (const b of prepared?.blobs ?? []) if (hashBytes(b.bytes) !== b.hash || await this.host.putBlob(this.canvasId, b.bytes) !== b.hash) fail('hash', 'checkpoint/resource write differs');
      if (nextSeq % interval === 0) {
        blobRefs = [...new Set([...blobRefs, ...[...checkpoints.values()].flatMap(checkpointBlobRefs)])];
        const bytes = new TextEncoder().encode(JSON.stringify({ ...candidate, events: [...this.current.events, committedEvent], requests: [...this.current.requests, requestRecord] }));
        const hash = await this.host.putBlob(this.canvasId, bytes); if (hash !== hashBytes(bytes)) fail('hash', 'snapshot write differs');
        snapshot = { hash, engineVersion: ENGINE_VERSION, schemaVersion: 1 as const };
      }
    }
    const previous = this.eventIndex.get(requestId)!;
    const body = event ?? (({ seq: _, ...rest }) => rest)(previous);
    const ack = commitAckSchema.parse(await this.host.append({ canvasId: this.canvasId, lease: this.options.lease, requestId, command, requestHash,
      expectedSeq: this.current.throughSeq, events: [{ body }], snapshot, blobRefs, deliveries: [] }));
    if (ack.duplicate) { await this.reload(); return ack; }
    if (known || ack.firstSeq !== this.current.throughSeq + 1 || ack.lastSeq !== ack.firstSeq) fail('sequence', 'invalid storage acknowledgment');
    candidate!.events.push(committedEvent!); candidate!.requests.push(requestRecord!);
    this.requestIndex.set(requestId, requestRecord!); this.eventIndex.set(requestId, committedEvent!); this.checkpointIndex = checkpoints; this.current = candidate!;
    return ack;
  }
  snapshot(): Promise<string> { return this.serialize(async () => {
    const bytes = new TextEncoder().encode(JSON.stringify(this.current)); const hash = await this.host.putBlob(this.canvasId, bytes);
    if (hash !== hashBytes(bytes)) fail('hash', 'snapshot write differs'); return hash;
  }); }
}
