import { contextBytes, feedbackBlobRefs } from './feedback.ts';
import { z } from 'zod';
import { documentSchema, ENGINE_VERSION, RECOVERY_PAGE_EVENTS, recoveryBundleSchema, commitAckSchema } from './protocol.ts';
import type { CanvasHost, EngineLease, DocumentState, Json, RecoveryBundle } from './protocol.ts';
import { Replayer, eventEnvelopeSchema, pendingEventSchema } from './events.ts';
import { hashJson } from './hash.ts';
import { hashBytes } from '../host/storage.ts';
import { validateDocument, fail } from './model.ts';
import { loadCheckpoint } from './checkpoints.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
export const requestRecordSchema = z.strictObject({ requestId: z.string().min(1), requestHash: z.string().regex(/^[a-f0-9]{64}$/), ack: commitAckSchema });
export type RequestRecord = z.infer<typeof requestRecordSchema>;
/**
 * A snapshot is a compact record of the materialized head, never a copy of the journal. The journal lives in SQLite;
 * the snapshot names its prefix by `journalDigest` (a chain over every event through `throughSeq`) and recovery verifies
 * both the digest and the state hash against its own replay of those stored events.
 */
export const snapshotSchema = z.strictObject({ schemaVersion: z.literal(1), engineVersion: z.literal(ENGINE_VERSION), format: z.literal('compact-1'), canvasId: z.string().min(1), sessionId: z.string().min(1), throughSeq: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER), state: documentSchema, stateHash: z.string().regex(/^[a-f0-9]{64}$/), initialHash: z.string().regex(/^[a-f0-9]{64}$/), journalDigest: z.string().regex(/^[a-f0-9]{64}$/) });
export type SnapshotBlob = z.infer<typeof snapshotSchema>;
/** The bytes of a compact snapshot. One builder, so the engine and every writer of a journal agree on them. */
export function encodeSnapshot(identity: { canvasId: string; sessionId: string }, throughSeq: number, state: DocumentState, stateHash: string, initialHash: string, journalDigest: string): Uint8Array {
    const blob: SnapshotBlob = { schemaVersion: 1, engineVersion: ENGINE_VERSION, format: 'compact-1', ...identity, throughSeq, state, stateHash, initialHash, journalDigest };
    return new TextEncoder().encode(JSON.stringify(blob));
}
/** The engine's in-memory head: the materialized state plus the journal and request index it was validated from. */
export type EngineSnapshot = { schemaVersion: 1; engineVersion: string; canvasId: string; sessionId: string; throughSeq: number; state: DocumentState; stateHash: string; initialHash: string;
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
    if (ref.engineVersion !== ENGINE_VERSION || ref.schemaVersion !== 1)
        fail('version', 'unsupported engine snapshot');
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
 * Validated recovery: one streaming pass over the stored journal, in bounded pages, with a heartbeat to the host. There is no
 * total deadline here; the host decides a stall (no heartbeat) is fatal, and its lease check on every call is the cancellation
 * point between batches. Each event is hydrated (blobs, checkpoint records) and applied exactly once. The snapshot, if any, is
 * checked against the replay at its sequence; it never replaces replaying.
 */
export async function recoverCanvas(host: CanvasHost, canvasId: string, lease: EngineLease, initial: DocumentState, sessionId: string, input?: RecoveryBundle) {
    const bundle = recoveryBundleSchema.parse(input ?? await host.load(canvasId, lease));
    const snap = bundle.snapshot ? await readSnapshot(host, canvasId, sessionId, initial, bundle.snapshot) : null;
    if (bundle.snapshot && bundle.snapshot.throughSeq > bundle.lastSeq)
        fail('sequence', 'snapshot is beyond the journal head');
    const checkpoints = new Map<string, HydratedCheckpoint>();
    const replayer = new Replayer(initial, { canvasId, sessionId }, checkpoints);
    const requests: RequestRecord[] = [];
    // Events a caller already holds are the journal prefix only if they start at the first event.
    let supplied = bundle.events.length && bundle.events[0].seq === 1 ? [...bundle.events] : [];
    let beat = now(), snapshotChecked = !snap;
    if (snap && snap.throughSeq === 0) {
        if (snap.journalDigest !== replayer.digest) fail('hash', 'snapshot journal reference differs');
        snapshotChecked = true;
    }
    while (replayer.lastSeq < bundle.lastSeq) {
        const page = supplied.length ? supplied.splice(0) : await host.readEvents(canvasId, replayer.lastSeq, RECOVERY_PAGE_EVENTS);
        if (!page.length)
            fail('sequence', 'incomplete recovery');
        for (const stored of page) {
            if (stored.seq > bundle.lastSeq)
                fail('sequence', 'journal is longer than its head');
            if (!stored.body || typeof stored.body !== 'object' || Array.isArray(stored.body) || Object.hasOwn(stored.body, 'seq'))
                fail('schema', 'invalid pending body');
            const event = eventEnvelopeSchema.parse({ ...stored.body, seq: stored.seq });
            await hydrate(host, canvasId, event, checkpoints);
            replayer.apply(event);
            requests.push({ requestId: event.eventId, requestHash: hashJson(originalCommand(event)), ack: { firstSeq: event.seq, lastSeq: event.seq, duplicate: false } });
            if (snap && event.seq === snap.throughSeq) {
                if (hashJson(replayer.state) !== snap.stateHash || replayer.digest !== snap.journalDigest)
                    fail('hash', 'snapshot state differs from committed history');
                snapshotChecked = true;
            }
            if (now() - beat > HEARTBEAT_MS) { await host.progress?.(canvasId, replayer.lastSeq); beat = now(); }
        }
        await host.progress?.(canvasId, replayer.lastSeq); beat = now();
    }
    if (replayer.lastSeq !== bundle.lastSeq)
        fail('sequence', 'incomplete recovery');
    if (!snapshotChecked)
        fail('hash', 'snapshot state differs from committed history');
    const result = replayer.result();
    return { schemaVersion: 1 as const, engineVersion: ENGINE_VERSION, canvasId, sessionId, throughSeq: result.lastSeq, state: result.state, stateHash: hashJson(result.state), initialHash: replayer.initialHash,
        requests, events: result.events, replayer, checkpoints, captures: result.capturedInteractions };
}
/** The blobs one event stands on, read and checked before the event is applied. */
async function hydrate(host: CanvasHost, canvasId: string, event: z.infer<typeof eventEnvelopeSchema>, checkpoints: Map<string, HydratedCheckpoint>) {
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
        checkpoints.set(record.id, await loadCheckpoint(record, hash => host.getBlob(canvasId, hash)));
    }
}
