import { contextBytes, feedbackBlobRefs } from './feedback.ts';
import { z } from 'zod';
import { documentSchema, ENGINE_VERSION, recoveryBundleSchema, commitAckSchema } from './protocol.ts';
import type { CanvasHost, EngineLease, DocumentState, Json, RecoveryBundle } from './protocol.ts';
import { replay, eventEnvelopeSchema, pendingEventSchema } from './events.ts';
import { hashJson } from './hash.ts';
import { hashBytes } from '../host/storage.ts';
import { validateDocument, fail } from './model.ts';
import { loadCheckpoint } from './checkpoints.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
export const requestRecordSchema = z.strictObject({ requestId: z.string().min(1), requestHash: z.string().regex(/^[a-f0-9]{64}$/), ack: commitAckSchema });
export type RequestRecord = z.infer<typeof requestRecordSchema>;
export const snapshotSchema = z.strictObject({ schemaVersion: z.literal(1), engineVersion: z.literal(ENGINE_VERSION), canvasId: z.string().min(1), sessionId: z.string().min(1), throughSeq: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER), state: documentSchema, stateHash: z.string().regex(/^[a-f0-9]{64}$/), initialHash: z.string().regex(/^[a-f0-9]{64}$/), requests: z.array(requestRecordSchema), events: z.array(eventEnvelopeSchema) });
export type EngineSnapshot = z.infer<typeof snapshotSchema>;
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
export async function recoverCanvas(host: CanvasHost, canvasId: string, lease: EngineLease, initial: DocumentState, sessionId: string, input?: RecoveryBundle): Promise<EngineSnapshot> {
    const bundle = recoveryBundleSchema.parse(input ?? await host.load(canvasId, lease));
    let state = initial, throughSeq = 0;
    let requests: RequestRecord[] = [], events: EngineSnapshot['events'] = [];
    if (bundle.snapshot) {
        const { ref } = bundle.snapshot;
        if (ref.engineVersion !== ENGINE_VERSION || ref.schemaVersion !== 1)
            fail('version', 'unsupported engine snapshot');
        const bytes = await host.getBlob(canvasId, ref.hash);
        if (hashBytes(bytes) !== ref.hash)
            fail('hash', 'snapshot bytes differ');
        const snap = snapshotSchema.parse(JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes)));
        if (snap.canvasId !== canvasId || snap.sessionId !== sessionId || snap.state.documentId !== initial.documentId || snap.throughSeq !== bundle.snapshot.throughSeq)
            fail('identity', 'snapshot identity differs');
        state = snap.state;
        throughSeq = snap.throughSeq;
        requests = snap.requests;
        events = snap.events;
        validateDocument(state);
        // The retained event metadata validates the request index even when the journal tail is empty.
        if (events.length !== throughSeq || events.some((e, i) => e.seq !== i + 1))
            fail('sequence', 'snapshot event index is incomplete');
        if (hashJson(state) !== snap.stateHash || hashJson(initial) !== snap.initialHash || (throughSeq === 0 && snap.stateHash !== snap.initialHash))
            fail('hash', 'snapshot state/genesis differs');
        let revision = initial.revision;
        for (const event of events) {
            if (event.canvasId !== canvasId || event.sessionId !== sessionId || event.documentId !== initial.documentId || event.baseRevision !== revision)
                fail('identity', 'snapshot event identity/ancestry differs');
            if (event.kind !== 'mutation' && event.kind !== 'restore.applied' && event.kind !== 'history.applied' && event.kind !== 'branch.forked' && event.revision !== revision)
                fail('revision', 'snapshot metadata changed revision');
            revision = event.revision;
        }
        if (revision !== state.revision)
            fail('revision', 'snapshot head differs');
    }
    const index = new Map<string, RequestRecord>();
    for (const r of requests) {
        if (index.has(r.requestId) || r.ack.duplicate || r.ack.firstSeq !== r.ack.lastSeq || r.ack.lastSeq > throughSeq)
            fail('identity', 'invalid request index');
        index.set(r.requestId, r);
    }
    for (const event of events) {
        const r = index.get(event.eventId);
        if (!r || r.requestHash !== hashJson(originalCommand(event)) || r.ack.firstSeq !== event.seq)
            fail('hash', 'snapshot request index differs');
    }
    if (requests.length !== events.length)
        fail('identity', 'extra snapshot request');
    const tail = bundle.events.map(e => {
        if (!e.body || typeof e.body !== 'object' || Array.isArray(e.body) || Object.hasOwn(e.body, 'seq'))
            fail('schema', 'invalid pending body');
        return { ...e.body, seq: e.seq };
    });
    const allEvents = [...events, ...tail.map(e => eventEnvelopeSchema.parse(e))];
    for (const event of allEvents) if (event.kind === 'resource' && event.payload.blobHash) {
        const bytes = await host.getBlob(canvasId, event.payload.blobHash);
        if (hashBytes(bytes) !== event.payload.blobHash || bytes.length !== event.payload.byteLength) fail('hash', 'registered resource blob differs');
    }
    // Trace references in snapshots too; native export never interprets comments.
    for (const event of allEvents) {
      const refs = event.kind === 'annotation.changed' ? (event.payload.fallback.cropHash ? [event.payload.fallback.cropHash] : [])
        : event.kind === 'feedback.sent' ? [event.payload.contextHash, ...feedbackBlobRefs(event.originalIntent.context)] : [];
      for (const hash of refs) if (hashBytes(await host.getBlob(canvasId, hash)) !== hash) fail('hash', 'feedback blob differs');
      if (event.kind === 'feedback.sent' && hashBytes(contextBytes(event.originalIntent.context)) !== event.payload.contextHash) fail('hash', 'frozen context differs');
    }
    const checkpoints = new Map<string, HydratedCheckpoint>();
    for (const event of allEvents) {
      const records = event.kind === 'checkpoint.created' ? [event.payload] : event.kind === 'history.applied' ? [event.payload.before, ...(event.payload.source ? [event.payload.source] : [])] : event.kind === 'restore.applied' && event.payload.lineage ? [event.payload.lineage.before] : [];
      for (const record of records) {
        if (checkpoints.has(record.id)) fail('identity', 'duplicate checkpoint ID');
        checkpoints.set(record.id, await loadCheckpoint(record, hash => host.getBlob(canvasId, hash)));
      }
    }
    // Materialized state is a cache, not a way around semantic/Merkle validation.
    // Replaying retained records also checks restore intent and source provenance.
    if (events.length) {
        const validated = replay(initial, events, 0, { canvasId, sessionId }, checkpoints);
        if (hashJson(validated.state) !== hashJson(state)) fail('hash', 'snapshot state differs from committed history');
    }
    const full = replay(initial, allEvents, 0, { canvasId, sessionId }, checkpoints);
    const result = { ...full, events: full.events.slice(events.length) };
    for (const event of result.events) {
        if (index.has(event.eventId))
            fail('identity', 'duplicate across snapshot');
        const r = { requestId: event.eventId, requestHash: hashJson(originalCommand(event)), ack: { firstSeq: event.seq, lastSeq: event.seq, duplicate: false } };
        index.set(r.requestId, r);
        requests.push(r);
    }
    if (result.lastSeq !== bundle.lastSeq)
        fail('sequence', 'incomplete recovery');
    return { schemaVersion: 1, engineVersion: ENGINE_VERSION, canvasId, sessionId, throughSeq: result.lastSeq, state: result.state, stateHash: hashJson(result.state), initialHash: hashJson(initial), requests, events: [...events, ...result.events] };
}
