import type { CanvasHost, AppendRequest, RecoveryBundle, DocumentState, EngineLease, CommitAck, SnapshotRef } from '../../src/engine/protocol.ts';
import { appendRequestSchema, ENGINE_VERSION } from '../../src/engine/protocol.ts';
import { hashJson } from '../../src/engine/hash.ts';
import { hashBytes } from '../../src/host/storage.ts';
import { encodeSnapshot } from '../../src/engine/recovery.ts';
export class MemoryCanvasHost implements CanvasHost {
    lease = { instanceId: 'engine-a', generation: '1' };
    enabled = true;
    bundle: RecoveryBundle = { lastSeq: 0, snapshot: null, events: [] };
    blobs = new Map<string, Uint8Array>();
    requests = new Map<string, {
        hash: string;
        ack: CommitAck;
    }>();
    intents = new Map<string, string>();
    deliveries: AppendRequest['deliveries'] = [];
    receipts = new Map<string, 'queued' | 'attempting' | 'delivered' | 'acknowledged' | 'failed' | 'uncertain'>();
    private failure: string | null = null;
    loseAck = false;
    /** Models native sealing: an authorized append that carries a snapshot ref comes back from `load` marked sealed. */
    sealSnapshots = false;
    seed(state: DocumentState) { const bytes = encodeSnapshot({ canvasId: 'canvas-a', sessionId: 'session-a' }, 0, state, hashJson(state), hashJson(state), hashJson(state)); const hash = hashBytes(bytes); this.blobs.set(hash, bytes); this.bundle.snapshot = { throughSeq: 0, ref: { hash, engineVersion: ENGINE_VERSION, schemaVersion: 1 } }; }
    failNextAppend(reason: string) { this.failure = reason; }
    private auth(id: string, lease = this.lease) { if (!this.enabled || id !== 'canvas-a' || lease.instanceId !== this.lease.instanceId || lease.generation !== this.lease.generation)
        throw new Error('authority'); }
    // Like native storage, the header only: the journal is read in pages.
    async load(id: string, lease: EngineLease) { this.auth(id, lease); return { lastSeq: this.bundle.lastSeq, snapshot: structuredClone(this.bundle.snapshot), events: [] }; }
    pageRequests: number[] = [];
    progressCalls: number[] = [];
    async readEvents(id: string, after: number, limit: number) { this.auth(id); this.pageRequests.push(after); return structuredClone(this.bundle.events.filter(e => e.seq > after).slice(0, limit)); }
    async progress(id: string, seq: number) { this.auth(id); this.progressCalls.push(seq); }
    async append(input: AppendRequest) { const r = appendRequestSchema.parse(input); this.auth(r.canvasId, r.lease); if (hashJson(r.command) !== r.requestHash)
        throw new Error('hash'); const old = this.requests.get(r.requestId); if (old) {
        if (old.hash !== r.requestHash)
            throw new Error('duplicate');
        return { ...old.ack, duplicate: true };
    } for (let i = 0; i < r.deliveries.length; i++) if (this.intents.get(r.deliveryIntents?.[i] ?? '') !== hashJson(r.deliveries[i])) throw new Error('delivery_authority');
    if (this.failure) {
        const f = this.failure;
        this.failure = null;
        throw new Error(f);
    } if (r.expectedSeq !== this.bundle.lastSeq)
        throw new Error('CAS'); for (const hash of [...r.blobRefs, ...(r.snapshot ? [r.snapshot.hash] : []), ...r.deliveries.map(d => d.contextHash)])
        await this.getBlob(r.canvasId, hash); const ack = { firstSeq: this.bundle.lastSeq + 1, lastSeq: this.bundle.lastSeq + r.events.length, duplicate: false }; const events = r.events.map((e, i) => ({ seq: ack.firstSeq + i, body: structuredClone(e.body) })); this.bundle.events.push(...events); this.bundle.lastSeq = ack.lastSeq; if (r.snapshot)
        this.bundle.snapshot = { throughSeq: ack.lastSeq, ref: r.snapshot, ...(this.sealSnapshots ? { sealed: true } : {}) }; this.requests.set(r.requestId, { hash: r.requestHash, ack }); this.deliveries.push(...structuredClone(r.deliveries)); r.deliveries.forEach(d => this.receipts.set(d.messageId, 'queued')); if (this.loseAck) {
        this.loseAck = false;
        throw new Error('ack-lost');
    } return ack; }
    snapshotRecords = 0;
    async recordSnapshot(id: string, input: { throughSeq: number; ref: SnapshotRef }) { this.auth(id); if (input.throughSeq !== this.bundle.lastSeq || input.throughSeq < 1 || !input.ref.journalDigest) throw new Error('CAS'); await this.getBlob(id, input.ref.hash);
        this.bundle.snapshot = { throughSeq: input.throughSeq, ref: input.ref, ...(this.sealSnapshots ? { sealed: true } : {}) }; this.snapshotRecords++; }
    async putBlob(id: string, bytes: Uint8Array) { this.auth(id); const hash = hashBytes(bytes); this.blobs.set(hash, bytes.slice()); return hash; }
    async getBlob(id: string, hash: string) { this.auth(id); const bytes = this.blobs.get(hash); if (!bytes || hashBytes(bytes) !== hash)
        throw new Error('missing/corrupt blob'); return bytes.slice(); }
    async deliveryStatus(id: string, messageId: string) { this.auth(id); const status = this.receipts.get(messageId); if (!status)
        throw new Error('receipt'); return status; }
}
