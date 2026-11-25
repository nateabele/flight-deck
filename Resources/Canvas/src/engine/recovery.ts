import { contextBytes, feedbackBlobRefs } from './feedback.ts';
import { z } from 'zod';
import { capturedControlSchema, documentSchema, ENGINE_VERSION, RECOVERY_PAGE_EVENTS, recoveryBundleSchema, commitAckSchema } from './protocol.ts';
import type { CanvasHost, EngineLease, DocumentState, Json, RecoveryBundle } from './protocol.ts';
import { Replayer, eventEnvelopeSchema, pendingEventSchema } from './events.ts';
import { hashJson, hashJsonTrusted } from './hash.ts';
import { hashBytes } from '../host/storage.ts';
import { validateDocument, fail } from './model.ts';
import { loadCheckpoint, newBlobVerification, pendingCheckpoint, settleCheckpoint } from './checkpoints.ts';
import type { BlobVerification } from './checkpoints.ts';
import type { HydratedCheckpoint, CheckpointRecord } from './checkpoints.ts';
export const requestRecordSchema = z.strictObject({ requestId: z.string().min(1), requestHash: z.string().regex(/^[a-f0-9]{64}$/), ack: commitAckSchema });
export type RequestRecord = z.infer<typeof requestRecordSchema>;
/**
 * A snapshot is a compact record of the materialized head, never a copy of the journal. The journal lives in SQLite;
 * the snapshot names its prefix by `journalDigest` (a chain over every event through `throughSeq`) and recovery verifies
 * both the digest and the state hash against its own replay of those stored events.
 */
export const snapshotSchema = z.strictObject({ schemaVersion: z.literal(1), engineVersion: z.literal(ENGINE_VERSION), format: z.literal('compact-1'), canvasId: z.string().min(1), sessionId: z.string().min(1), throughSeq: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER), state: documentSchema, stateHash: z.string().regex(/^[a-f0-9]{64}$/), initialHash: z.string().regex(/^[a-f0-9]{64}$/), journalDigest: z.string().regex(/^[a-f0-9]{64}$/), captured: z.array(z.strictObject({ revision: z.string().min(1), control: capturedControlSchema })).optional() });
export type SnapshotBlob = z.infer<typeof snapshotSchema>;
/** The captured control state a snapshot carries (empty almost always), in the order the engine holds it. */
export type SavedCapture = NonNullable<SnapshotBlob['captured']>[number];
/**
 * The bytes of a compact snapshot. One builder, so the engine and every writer of a journal agree on them.
 * `captured` is the one piece of bookkeeping that cannot be rebuilt from the journal without reducing it (it is filtered
 * against every intermediate document), so a snapshot started from carries it; it is omitted when empty.
 */
export function encodeSnapshot(identity: { canvasId: string; sessionId: string }, throughSeq: number, state: DocumentState, stateHash: string, initialHash: string, journalDigest: string, captured: SavedCapture[] = []): Uint8Array {
    const blob: SnapshotBlob = { schemaVersion: 1, engineVersion: ENGINE_VERSION, format: 'compact-1', ...identity, throughSeq, state, stateHash, initialHash, journalDigest, ...(captured.length ? { captured } : {}) };
    return new TextEncoder().encode(JSON.stringify(blob));
}
/** The engine's in-memory head: the materialized state plus the journal and request index it was validated from. */
export type EngineSnapshot = { schemaVersion: 1; engineVersion: string; canvasId: string; sessionId: string; throughSeq: number; state: DocumentState; initialHash: string;
    requests: RequestRecord[]; events: z.infer<typeof eventEnvelopeSchema>[] };
// These fields are the submitted metadata command. Canvas identity and revision clocks
// are derived only in the serialized queue, so late feedback and retries hash identically.
const metadataKeys = { eventId: true, actorId: true, scopeId: true, transactionId: true, kind: true, payload: true } as const;
export const metadataCommandSchema = z.discriminatedUnion('kind', [
    pendingEventSchema.options[1].pick(metadataKeys),
    pendingEventSchema.options[2].pick(metadataKeys),
    pendingEventSchema.options[3].pick(metadataKeys),
    pendingEventSchema.options[4].pick(metadataKeys),
    pendingEventSchema.options[5].pick(metadataKeys),
]);
export type MetadataCommand = z.infer<typeof metadataCommandSchema>;
export function originalCommand(event: z.infer<typeof eventEnvelopeSchema> | z.infer<typeof pendingEventSchema>): Json {
    if (event.kind === 'checkpoint.created' || event.kind === 'restore.applied' || event.kind === 'history.applied' || event.kind === 'branch.forked' || event.kind === 'annotation.changed' || event.kind === 'feedback.sent') return event.originalIntent;
    if (event.kind === 'mutation')
        return event.payload;
    const { eventId, actorId, scopeId, transactionId, kind, payload } = event;
    return metadataCommandSchema.parse({ eventId, actorId, scopeId, transactionId, kind, payload });
}
/** Replay is allowed to run as long as it makes progress; the host gets a heartbeat at least this often (and after every page). */
const HEARTBEAT_MS = 2000;
const now = () => globalThis.performance.now();
async function readSnapshot(host: CanvasHost, canvasId: string, sessionId: string, initial: DocumentState, stored: NonNullable<RecoveryBundle['snapshot']>): Promise<SnapshotBlob | null> {
    const { ref } = stored;
    const bytes = await host.getBlob(canvasId, ref.hash);
    if (hashBytes(bytes) !== ref.hash)
        fail('hash', 'snapshot bytes differ');
    const raw = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
    // Snapshots written before the compact format embedded the whole journal. They are only an optimization over the
    // journal, which is complete in storage, so recovery replays the journal itself and does not need them.
    if (raw && typeof raw === 'object' && !('format' in raw))
        return null;
    const snap = snapshotSchema.parse(raw);
    if (snap.canvasId !== canvasId || snap.sessionId !== sessionId || snap.state.documentId !== initial.documentId || snap.throughSeq !== stored.throughSeq)
        fail('identity', 'snapshot identity differs');
    validateDocument(snap.state);
    if (hashJson(snap.state) !== snap.stateHash || hashJson(initial) !== snap.initialHash || (snap.throughSeq === 0 && snap.stateHash !== snap.initialHash))
        fail('hash', 'snapshot state/genesis differs');
    return snap;
}
function checkpointRecords(event: z.infer<typeof eventEnvelopeSchema>) {
    return event.kind === 'checkpoint.created' ? [event.payload] : event.kind === 'history.applied' ? [event.payload.before, ...(event.payload.source ? [event.payload.source] : [])] : event.kind === 'restore.applied' && event.payload.lineage ? [event.payload.lineage.before] : [];
}
/**
 * Loads and verifies the checkpoints a sealed snapshot's prefix named, off the path to "ready". The records are in the journal events the digest pass
 * already proved; their blobs (a thousand node blobs for a thousand-node checkpoint) are what is expensive, and nothing reads them until something uses
 * a checkpoint. `ensure` verifies one, `all` the rest, one per turn of the event loop. A checkpoint that fails verification stays refusing, with the
 * failure, for every later use; it never becomes readable.
 */
export class CheckpointHydrator {
    private records = new Map<string, { record: CheckpointRecord; placeholder: HydratedCheckpoint }>();
    private loading = new Map<string, Promise<void>>();
    cancelled = false;
    private read: (hash: string) => Promise<Uint8Array>; private verified: BlobVerification;
    constructor(read: (hash: string) => Promise<Uint8Array>, verified: BlobVerification) { this.read = read; this.verified = verified; }
    get pending() { return this.records.size; }
    add(record: CheckpointRecord): HydratedCheckpoint {
        const placeholder = pendingCheckpoint(record);
        this.records.set(record.id, { record, placeholder });
        return placeholder;
    }
    ensure(id: string): Promise<void> {
        const entry = this.records.get(id);
        if (!entry) return this.loading.get(id) ?? Promise.resolve();
        let loading = this.loading.get(id);
        if (!loading) {
            loading = loadCheckpoint(entry.record, this.read, this.verified).then(
                loaded => { settleCheckpoint(entry.placeholder, loaded); this.records.delete(id); },
                error => fail('hash', `checkpoint ${id} failed verification: ${String((error as Error)?.message ?? error)}`));
            loading.catch(() => { });
            this.loading.set(id, loading);
        }
        return loading;
    }
    async all() {
        for (const id of [...this.records.keys()]) {
            if (this.cancelled) return;
            await this.ensure(id);
            await new Promise<void>(resolve => setTimeout(resolve, 0));
        }
    }
}
/** The retained checkpoints an event needs data from when it is reduced: the one a restore or history step starts from, and a grouping parent. */
function referencedCheckpoints(event: z.infer<typeof eventEnvelopeSchema>): string[] {
    if (event.kind === 'restore.applied') return [event.originalIntent.request.checkpointId];
    if (event.kind === 'history.applied') return [event.payload.sourceCheckpointId, event.payload.before.id];
    if (event.kind === 'checkpoint.created' && event.payload.parentCheckpointId) return [event.payload.parentCheckpointId];
    return [];
}
/** A replay this long (in reduced events) is worth one snapshot at the next commit, so the next open does not pay it again. */
export const RESEAL_AFTER_EVENTS = RECOVERY_PAGE_EVENTS;
/** Where the time of one recovery went, in ms: reading journal pages, decoding events, hydrating blobs and checkpoints, absorbing or reducing, and hashing each event's original command for the request index. */
export type RecoveryTimings = { read: number; decode: number; hydrate: number; absorb: number; reduce: number; requests: number; snapshot: number; total: number };
export type RecoveryReport = { mode: 'snapshot' | 'full'; reason: string | null; absorbed: number; reduced: number };
/**
 * Validated recovery: one streaming pass over the stored journal, in bounded pages, with a heartbeat to the host. There is no
 * total deadline here; the host decides a stall (no heartbeat) is fatal, and its lease check on every call is the cancellation
 * point between batches. Each event is hydrated (blobs, checkpoint records) and read exactly once.
 *
 * Two ways through that pass:
 *  - Started from a sealed snapshot. Native says the snapshot is sealed only after verifying an HMAC it computed when an
 *    authorized, leased append carried the snapshot (the engine never sees the key). The engine still checks identity, the
 *    snapshot's document (once) and its state hash, and streams events 1..throughSeq into the journal digest without reducing
 *    them (`Replayer.absorb`); the digest must equal the sealed one. Only events after throughSeq are reduced and validated.
 *  - Full replay: every event is reduced and validated, and a snapshot, if any, is checked against the replay at its sequence.
 *    This is the way for a snapshot that is unsealed, has a seal that did not verify, is a legacy format or another engine
 *    version, or whose journal digest the stored events do not reproduce. Those are reported as the reason, never as a failure.
 * A snapshot that IS sealed but whose identity, state hash or head does not hold is corruption and still fails closed.
 */
export async function recoverCanvas(host: CanvasHost, canvasId: string, lease: EngineLease, initial: DocumentState, sessionId: string, input?: RecoveryBundle) {
    const started = now(), timings: RecoveryTimings = { read: 0, decode: 0, hydrate: 0, absorb: 0, reduce: 0, requests: 0, snapshot: 0, total: 0 };
    const bundle = recoveryBundleSchema.parse(input ?? await host.load(canvasId, lease));
    const stored = bundle.snapshot;
    let reason: string | null = null, snap: SnapshotBlob | null = null;
    if (stored && (stored.ref.engineVersion !== ENGINE_VERSION || stored.ref.schemaVersion !== 1)) {
        reason = 'the snapshot is from another engine version';
    } else if (stored) {
        const at = now(); snap = await readSnapshot(host, canvasId, sessionId, initial, stored); timings.snapshot = now() - at;
        if (!snap) reason = 'the snapshot is in a legacy format';
    }
    if (stored && stored.throughSeq > bundle.lastSeq)
        fail('sequence', 'snapshot is beyond the journal head');
    if (snap && snap.throughSeq > 0) {
        if (stored!.sealed !== true) reason = 'the snapshot is not sealed';
        else if (stored!.ref.journalDigest !== snap.journalDigest) reason = 'the sealed journal digest is not the snapshot\'s';
    }
    const startable = !!snap && snap.throughSeq > 0 && reason === null;
    const passes = [startable];
    for (let attempt = 0; attempt < 2; attempt++) {
        const run = await replayPass(host, canvasId, sessionId, initial, bundle, snap, passes[attempt], timings);
        if (run !== 'digest') return finish(run, passes[attempt] ? 'snapshot' : 'full', reason);
        // The stored events are not the journal the seal covers. The journal is the authority: replay all of it, and do not rely on the snapshot.
        reason = 'the stored journal does not reproduce the sealed snapshot\'s digest'; snap = null; passes.push(false);
    }
    return fail('hash', 'recovery did not complete');
    function finish(run: Exclude<Awaited<ReturnType<typeof replayPass>>, 'digest'>, mode: RecoveryReport['mode'], why: string | null) {
        const result = run.replayer.result();
        const recovery: RecoveryReport = { mode, reason: why, absorbed: run.absorbed, reduced: run.reduced };
        return { schemaVersion: 1 as const, engineVersion: ENGINE_VERSION, canvasId, sessionId, throughSeq: result.lastSeq, state: result.state, stateHash: hashJson(result.state), initialHash: run.replayer.initialHash,
            requests: run.requests, events: result.events, replayer: run.replayer, checkpoints: run.checkpoints, hydrator: run.hydrator, captures: result.capturedInteractions, recovery, timings: { ...timings, total: now() - started },
            needsSnapshot: mode === 'full' && run.reduced >= RESEAL_AFTER_EVENTS };
    }
}
async function replayPass(host: CanvasHost, canvasId: string, sessionId: string, initial: DocumentState, bundle: RecoveryBundle, snap: SnapshotBlob | null, fromSnapshot: boolean, timings: RecoveryTimings) {
    let mark = now();
    const lap = (key: Exclude<keyof RecoveryTimings, 'total'>) => { const at = now(); timings[key] += at - mark; mark = at; };
    const checkpoints = new Map<string, HydratedCheckpoint>(), verified = newBlobVerification();
    // Starting from a sealed snapshot, the checkpoints of the prefix it covers are verified later (`hydrator`), not before ready.
    const hydrator = new CheckpointHydrator(hash => host.getBlob(canvasId, hash), verified);
    const replayer = new Replayer(initial, { canvasId, sessionId }, checkpoints);
    const requests: RequestRecord[] = [];
    let absorbed = 0, reduced = 0;
    // Events a caller already holds are the journal prefix only if they start at the first event.
    let supplied = bundle.events.length && bundle.events[0].seq === 1 ? [...bundle.events] : [];
    let beat = now(), snapshotChecked = !snap;
    if (snap && snap.throughSeq === 0) {
        if (snap.journalDigest !== replayer.digest) fail('hash', 'snapshot journal reference differs');
        snapshotChecked = true;
    }
    while (replayer.lastSeq < bundle.lastSeq) {
        mark = now();
        const page = supplied.length ? supplied.splice(0) : await host.readEvents(canvasId, replayer.lastSeq, RECOVERY_PAGE_EVENTS);
        lap('read');
        if (!page.length)
            fail('sequence', 'incomplete recovery');
        for (const stored of page) {
            if (stored.seq > bundle.lastSeq)
                fail('sequence', 'journal is longer than its head');
            if (!stored.body || typeof stored.body !== 'object' || Array.isArray(stored.body) || Object.hasOwn(stored.body, 'seq'))
                fail('schema', 'invalid pending body');
            mark = now();
            const event = eventEnvelopeSchema.parse({ ...stored.body, seq: stored.seq });
            lap('decode');
            const prefix = fromSnapshot && event.seq <= snap!.throughSeq;
            // A restore or history step folds in the tree of the checkpoint it came from (the history projection walks it), so that one is loaded now.
            for (const id of referencedCheckpoints(event)) await hydrator.ensure(id);
            // A rollback that frees IDs reads every retained checkpoint's node set and reference targets to know which IDs stay reserved.
            if (!prefix && (event.kind === 'restore.applied' ? event.payload.plan.released : event.kind === 'history.applied' ? event.payload.plan.restore?.released ?? event.payload.plan.released : undefined)) await hydrator.all();
            await hydrate(host, canvasId, event, checkpoints, verified, prefix ? hydrator : null);
            // The source a history step embeds is registered by `hydrate` just above, and its projection reads that tree: verify it before the fold.
            if (event.kind === 'history.applied' && event.payload.source) await hydrator.ensure(event.payload.source.id);
            lap('hydrate');
            if (prefix) {
                replayer.absorb(event); absorbed++;
                if (event.seq === snap!.throughSeq) {
                    if (replayer.digest !== snap!.journalDigest) return 'digest' as const;
                    replayer.startFrom(snap!); snapshotChecked = true;
                }
            } else {
                replayer.apply(event, true); reduced++;
                if (snap && !fromSnapshot && event.seq === snap.throughSeq) {
                    if (hashJson(replayer.state) !== snap.stateHash || replayer.digest !== snap.journalDigest)
                        fail('hash', 'snapshot state differs from committed history');
                    snapshotChecked = true;
                }
            }
            lap(prefix ? 'absorb' : 'reduce');
            requests.push({ requestId: event.eventId, requestHash: hashJsonTrusted(originalCommand(event)), ack: { firstSeq: event.seq, lastSeq: event.seq, duplicate: false } });
            lap('requests');
            if (now() - beat > HEARTBEAT_MS) { await host.progress?.(canvasId, replayer.lastSeq); beat = now(); }
        }
        await host.progress?.(canvasId, replayer.lastSeq); beat = now();
    }
    if (replayer.lastSeq !== bundle.lastSeq)
        fail('sequence', 'incomplete recovery');
    if (!snapshotChecked)
        fail('hash', 'snapshot state differs from committed history');
    return { replayer, requests, checkpoints, absorbed, reduced, hydrator };
}
/** The blobs one event stands on, read and checked before the event is applied. */
async function hydrate(host: CanvasHost, canvasId: string, event: z.infer<typeof eventEnvelopeSchema>, checkpoints: Map<string, HydratedCheckpoint>, verified: BlobVerification, lazy: CheckpointHydrator | null) {
    if (event.kind === 'resource' && event.payload.blobHash) {
        const bytes = await host.getBlob(canvasId, event.payload.blobHash);
        if (hashBytes(bytes) !== event.payload.blobHash || bytes.length !== event.payload.byteLength) fail('hash', 'registered resource blob differs');
    }
    // Native export never interprets comments, so the journal is the only place their blob references are traced.
    const refs = event.kind === 'annotation.changed' ? (event.payload.fallback.cropHash ? [event.payload.fallback.cropHash] : [])
        : event.kind === 'feedback.sent' ? [event.payload.contextHash, ...feedbackBlobRefs(event.originalIntent.context)] : [];
    for (const hash of refs) if (hashBytes(await host.getBlob(canvasId, hash)) !== hash) fail('hash', 'feedback blob differs');
    if (event.kind === 'feedback.sent' && hashBytes(contextBytes(event.originalIntent.context)) !== event.payload.contextHash) fail('hash', 'frozen context differs');
    for (const record of checkpointRecords(event)) {
        if (checkpoints.has(record.id)) fail('identity', 'duplicate checkpoint ID');
        checkpoints.set(record.id, lazy ? lazy.add(record) : await loadCheckpoint(record, hash => host.getBlob(canvasId, hash), verified));
    }
}
