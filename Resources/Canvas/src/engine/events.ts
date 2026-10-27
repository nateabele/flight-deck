import { z } from 'zod';
import { commandSchema, feedbackSchema, checkpointSchema, resourceSchema, actionSchema, ENGINE_VERSION } from './protocol.ts';
import type { Command, DocumentState, DocumentRevision } from './protocol.ts';
import { reduce } from './reduce.ts';
import { fail, validateDocument } from './model.ts';
import { hashScope } from './hash.ts';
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
export function replay(initial: DocumentState, input: unknown[], throughSeq = 0, identity?: { canvasId: string; sessionId: string }) {
  validateDocument(initial);
  let state = initial, lastSeq = throughSeq;
  let origin = identity;
  const seen = new Set<string>();
  const revisions: DocumentRevision[] = [];
  const events: EventEnvelope[] = [];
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
      state = next;
    } else if (event.revision !== state.revision) fail('revision', 'non-design event changed design revision');
    seen.add(event.eventId); events.push(event); lastSeq = event.seq;
  }
  return { state, lastSeq, revisions, events, engineVersion: ENGINE_VERSION };
}
