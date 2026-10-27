import { commandSchema, commitAckSchema, ENGINE_VERSION } from './protocol.ts';
import type { CanvasHost, EngineLease, Command, DocumentState, CommitAck, Json, RecoveryBundle } from './protocol.ts';
import { prepareMutation, pendingEventSchema, replay } from './events.ts';
import type { PendingEnvelope, EventEnvelope } from './events.ts';
import { fail } from './model.ts';
import { hashJson } from './hash.ts';
import { recoverCanvas, metadataCommandSchema, originalCommand } from './recovery.ts';
import type { EngineSnapshot, MetadataCommand, RequestRecord } from './recovery.ts';
import { hashBytes } from '../host/storage.ts';
export type EngineOptions = {
    lease: EngineLease;
    initial: DocumentState;
    sessionId: string;
    snapshotEvery?: number;
};
export class CanvasEngine {
    private current!: EngineSnapshot;
    private requestIndex = new Map<string, RequestRecord>();
    private eventIndex = new Map<string, EventEnvelope>();
    private queue: Promise<unknown> = Promise.resolve();
    private host: CanvasHost;
    private canvasId: string;
    private options: EngineOptions;
    private constructor(host: CanvasHost, canvasId: string, options: EngineOptions) { this.host = host; this.canvasId = canvasId; this.options = options; }
    static async open(host: CanvasHost, canvasId: string, options: EngineOptions) {
        const engine = new CanvasEngine(host, canvasId, structuredClone(options));
        await engine.recover();
        return engine;
    }
    get state(): DocumentState { return structuredClone(this.current.state); }
    get lastSeq(): number { return this.current.throughSeq; }
    private serialize<T>(work: () => Promise<T>): Promise<T> { const next = this.queue.then(work); this.queue = next.catch(() => { }); return next; }
    private async reload(bundle?: RecoveryBundle) { const next = await recoverCanvas(this.host, this.canvasId, this.options.lease, this.options.initial, this.options.sessionId, bundle); this.current = next; this.requestIndex = new Map(next.requests.map(r => [r.requestId, r])); this.eventIndex = new Map(next.events.map(e => [e.eventId, e])); }
    recover(bundle?: RecoveryBundle): Promise<void> { return this.serialize(() => this.reload(bundle)); }
    async submit(input: Command): Promise<CommitAck> {
        const command = commandSchema.parse(input);
        return this.serialize(async () => this.commit(command, () => prepareMutation(this.current.state, command, { canvasId: this.canvasId, sessionId: this.options.sessionId })));
    }
    // Compatibility entry for UI envelopes: identity is checked, while revision clocks
    // are deliberately discarded in favor of the stable metadata command below.
    async submitEvent(input: PendingEnvelope): Promise<CommitAck> {
        const event = pendingEventSchema.parse(input);
        if (event.canvasId !== this.canvasId || event.sessionId !== this.options.sessionId || event.documentId !== this.options.initial.documentId)
            fail('identity', 'foreign event');
        if (event.kind === 'mutation')
            return this.submit(event.payload);
        return this.submitMetadata(metadataCommandSchema.parse(originalCommand(event)));
    }
    async submitMetadata(input: MetadataCommand): Promise<CommitAck> {
        const command = metadataCommandSchema.parse(input);
        return this.serialize(() => this.commit(command, () => pendingEventSchema.parse({
            ...command, schemaVersion: 1, canvasId: this.canvasId, sessionId: this.options.sessionId,
            documentId: this.current.state.documentId, branchId: this.current.state.branchId,
            baseRevision: this.current.state.revision, revision: this.current.state.revision,
        })));
    }
    private async commit(command: Json, prepare: () => PendingEnvelope): Promise<CommitAck> {
        const requestId = (command as {
            eventId: string;
        }).eventId, requestHash = hashJson(command);
        const known = this.requestIndex.get(requestId);
        if (known && known.requestHash !== requestHash)
            fail('duplicate', 'request ID reused');
        // A known retry bypasses stale semantic validation but still crosses native authorization.
        const event = known ? undefined : pendingEventSchema.parse(prepare());
        if (event && (event.canvasId !== this.canvasId || event.sessionId !== this.options.sessionId || event.documentId !== this.current.state.documentId || event.baseRevision !== this.current.state.revision || event.branchId !== this.current.state.branchId || (event.kind !== 'mutation' && event.revision !== this.current.state.revision)))
            fail('identity', 'event does not describe current canvas');
        let snapshot = null;
        let candidate: EngineSnapshot | undefined;
        let committedEvent: EventEnvelope | undefined;
        let requestRecord: RequestRecord | undefined;
        if (event) {
            const validated = replay(this.current.state, [{ ...event, seq: this.current.throughSeq + 1 }], this.current.throughSeq, { canvasId: this.canvasId, sessionId: this.options.sessionId });
            const nextSeq = validated.lastSeq;
            committedEvent = validated.events[0];
            requestRecord = { requestId, requestHash, ack: { firstSeq: nextSeq, lastSeq: nextSeq, duplicate: false } };
            candidate = { ...this.current, state: validated.state, stateHash: hashJson(validated.state), throughSeq: nextSeq };
            const interval = this.options.snapshotEvery ?? 100;
            if (!Number.isSafeInteger(interval) || interval < 1)
                fail('bounds', 'invalid snapshot interval');
            if (nextSeq % interval === 0) {
                const bytes = new TextEncoder().encode(JSON.stringify({ ...candidate, events: [...this.current.events, committedEvent], requests: [...this.current.requests, requestRecord] }));
                const hash = await this.host.putBlob(this.canvasId, bytes);
                if (hash !== hashBytes(bytes))
                    fail('hash', 'snapshot write differs');
                snapshot = { hash, engineVersion: ENGINE_VERSION, schemaVersion: 1 as const };
            }
        }
        const ack = commitAckSchema.parse(await this.host.append({ canvasId: this.canvasId, lease: this.options.lease, requestId, command, requestHash, expectedSeq: this.current.throughSeq, events: [{ body: event ?? (({ seq: _seq, ...body }) => body)(this.eventIndex.get(requestId)!) }], snapshot, blobRefs: [], deliveries: [] }));
        if (ack.duplicate) {
            await this.reload();
            return ack;
        }
        if (known || ack.firstSeq !== this.current.throughSeq + 1 || ack.lastSeq !== ack.firstSeq)
            fail('sequence', 'invalid storage acknowledgment');
        // The candidate stays private until durable success. A read failure after commit must not
        // turn an otherwise acknowledged command into an avoidable ambiguous result.
        candidate!.events.push(committedEvent!);
        candidate!.requests.push(requestRecord!);
        this.requestIndex.set(requestId, requestRecord!);
        this.eventIndex.set(requestId, committedEvent!);
        this.current = candidate!;
        return ack;
    }
    snapshot(): Promise<string> {
        return this.serialize(async () => {
            const bytes = new TextEncoder().encode(JSON.stringify(this.current));
            const hash = await this.host.putBlob(this.canvasId, bytes);
            if (hash !== hashBytes(bytes))
                fail('hash', 'snapshot write differs');
            return hash;
        });
    }
}
