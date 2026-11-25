import { z } from 'zod';
// Production CSP forbids eval; Zod must use its interpreter for every schema.
z.config({ jitless: true });
export type NodeId = string;
export type RevisionId = string;
export type BranchId = string;
export type CheckpointId = string;
export const SCHEMA_VERSION = 1;
export const ENGINE_VERSION = 'canvas-engine-1';
export type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
// Zod records omit __proto__, changing valid commands and their fingerprints.
// Define every parsed own key as data so cloning cannot invoke prototype setters.
export function losslessRecord<T>(valueSchema: z.ZodType<T>, keySchema = z.string()): z.ZodType<Record<string, T>> {
  return z.unknown().transform((input, ctx) => {
    if (input === null || typeof input !== 'object' || Array.isArray(input) ||
        (Object.getPrototypeOf(input) !== Object.prototype && Object.getPrototypeOf(input) !== null)) {
      ctx.addIssue({ code: 'custom', message: 'expected a JSON object' });
      return z.NEVER;
    }
    const output: Record<string, T> = {};
    for (const key of Object.keys(input)) {
      const parsedKey = keySchema.safeParse(key);
      const parsedValue = valueSchema.safeParse((input as Record<string, unknown>)[key]);
      if (!parsedKey.success) {
        for (const issue of parsedKey.error.issues) ctx.addIssue({ code: 'custom', message: issue.message, path: [key, ...issue.path] });
      }
      if (!parsedValue.success) {
        for (const issue of parsedValue.error.issues) ctx.addIssue({ code: 'custom', message: issue.message, path: [key, ...issue.path] });
      }
      if (parsedKey.success && parsedValue.success) {
        Object.defineProperty(output, key, { value: parsedValue.data, enumerable: true, writable: true, configurable: true });
      }
    }
    return output;
  });
}
export const jsonSchema: z.ZodType<Json> = z.lazy(() => z.union([z.null(), z.boolean(), z.number().finite(), z.string(), z.array(jsonSchema), losslessRecord(jsonSchema)]));
const id = z.string().min(1);
const hash = z.string().regex(/^[0-9a-f]{64}$/);
const seq = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);
const props = losslessRecord(jsonSchema);
export const nodeSchema = z.strictObject({ id, type: id, props, children: z.array(id) }).superRefine((n, ctx) => {
  if (n.type === 'text' && (typeof n.props.text !== 'string' || Object.keys(n.props).length !== 1 || n.children.length)) ctx.addIssue({ code: 'custom', message: 'text nodes require only text and no children' });
});
export type PreviewNode = z.infer<typeof nodeSchema>;
export const operationSchema = z.discriminatedUnion('op', [
  z.strictObject({ op: z.literal('setType'), nodeId: id, type: id }),
  z.strictObject({ op: z.literal('insert'), parentId: id, beforeId: id.nullable(), node: nodeSchema }),
  z.strictObject({ op: z.literal('move'), nodeId: id, parentId: id, beforeId: id.nullable() }),
  z.strictObject({ op: z.literal('remove'), nodeId: id }),
  z.strictObject({ op: z.literal('setProps'), nodeId: id, set: props, unset: z.array(id) }),
  z.strictObject({ op: z.literal('text'), nodeId: id, text: z.string() }),
]);
export type Operation = z.infer<typeof operationSchema>;
export const commandSchema = z.strictObject({ eventId: id, actorId: id, scopeId: id, branchId: id, baseRevision: id, transactionId: id, operations: z.array(operationSchema).min(1) });
export type Command = z.infer<typeof commandSchema>;
export const documentSchema = z.strictObject({ documentId: id, revision: id, branchId: id, rootId: id, nodes: losslessRecord(nodeSchema, id), tombstones: z.array(id) });
export type DocumentState = z.infer<typeof documentSchema>;
export const revisionSchema = z.strictObject({ id, parentRevision: id.nullable(), branchId: id, sourceCheckpointId: id.nullable(), treeHash: hash });
export type DocumentRevision = z.infer<typeof revisionSchema>;
export const scopedHistorySchema = z.strictObject({ id, scopeId: id, previousEntryId: id.nullable(), sourceCheckpointId: id, resultingRevision: id });
export type ScopedHistoryEntry = z.infer<typeof scopedHistorySchema>;
export const checkpointSchema = z.strictObject({ id, label: z.string(), scopeId: id, parentCheckpointId: id.nullable(), branchId: id, revision: id, seq, treeHash: hash, dependencyHash: hash, interactionSnapshotHash: hash.nullable() });
export type Checkpoint = z.infer<typeof checkpointSchema>;
export const statePolicySchema = z.enum(['preserve-compatible', 'restore-captured']);
export type StatePolicy = z.infer<typeof statePolicySchema>;
// Durable UI state is deliberately narrower than the renderer's ephemeral state.
// Passwords, caret/selection, browser objects and unregistered serializers never cross it.
export const capturedControlSchema = z.strictObject({ nodeId: id, identity: z.string(), serializerVersion: z.literal(1),
  value: z.union([z.string(), z.boolean()]) });
export const interactionSnapshotSchema = z.strictObject({ schemaVersion: z.literal(1), revision: id,
  controls: z.array(capturedControlSchema) });
export type InteractionSnapshot = z.infer<typeof interactionSnapshotSchema>;
export const checkpointCommandSchema = z.strictObject({ kind: z.literal('checkpoint.create'), eventId: id, actorId: id,
  checkpointId: id, scopeId: id, expectedRevision: id,
  // Optional pin to the branch the caller is looking at: a checkpoint of another branch at the same moment is refused.
  expectedBranchId: id.optional(), label: z.string(), parentCheckpointId: id.nullable(),
  capture: z.literal('supported').nullable().default(null) });
export type CheckpointCommand = z.infer<typeof checkpointCommandSchema>;
export const restoreRequestSchema = z.strictObject({ eventId: id, actorId: id, checkpointId: id, scopeId: id, expectedRevision: id, expectedScopeHash: hash, statePolicy: statePolicySchema, insertion: z.strictObject({ parentId: id, beforeId: id.nullable() }).nullable() });
export type RestoreRequest = z.infer<typeof restoreRequestSchema>;
export const restoreCommandSchema = z.strictObject({ kind: z.literal('restore.apply'), request: restoreRequestSchema, planHash: hash });
export type RestoreCommand = z.infer<typeof restoreCommandSchema>;
export const historyRequestSchema = z.strictObject({ eventId: id, actorId: id, scopeId: id,
  direction: z.enum(['back', 'forward', 'select', 'undo', 'branch']), targetId: id.nullable(),
  expectedRevision: id, statePolicy: statePolicySchema, insertion: restoreRequestSchema.shape.insertion });
export type HistoryRequest = z.infer<typeof historyRequestSchema>;
export const historyCommandSchema = z.strictObject({ kind: z.literal('history.apply'), request: historyRequestSchema, planHash: hash });
export const forkCommandSchema = z.strictObject({ kind: z.literal('branch.fork'), eventId: id, actorId: id,
  branchId: id, label: z.string().max(200), expectedRevision: id });
export const branchRecordSchema = z.strictObject({ id, parentBranchId: id, forkRevision: id,
  sourceCheckpointId: id.nullable(), label: z.string() });
export type BranchRecord = z.infer<typeof branchRecordSchema>;
const commentText = z.string().min(1).max(8192).refine(s => s.trim().length > 0, 'Comment must contain text');
export const annotationCommandSchema = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('annotation.create'), eventId: id, actorId: id, threadId: id, nodeId: id, subjectRevision: id, text: commentText, cropHash: hash.nullable() }),
  z.strictObject({ kind: z.literal('annotation.reply'), eventId: id, actorId: id, threadId: id, text: commentText }),
  z.strictObject({ kind: z.literal('annotation.resolve'), eventId: id, actorId: id, threadId: id }),
  z.strictObject({ kind: z.literal('annotation.reopen'), eventId: id, actorId: id, threadId: id }),
]);
export type AnnotationCommand = z.infer<typeof annotationCommandSchema>;
export const annotationSchema = z.strictObject({ threadId: id, nodeId: id, subjectRevision: id, text: commentText,
  status: z.enum(['open', 'resolved']), fallback: z.strictObject({ label: z.string().max(1024), ancestry: z.array(id).max(256), cropHash: hash.nullable() }),
  replies: z.array(z.strictObject({ id, actorId: id, text: commentText })).max(512),
  // Author of the root comment. Absent on records written before it was stored.
  actorId: id.optional() });
export type Annotation = z.infer<typeof annotationSchema>;
// A canvas owned by an intake delivers to one of its threads, not to a terminal session: the destination names it.
export const deliveryDestinationSchema = z.strictObject({ kind: z.literal('intakeThread'), intakeId: id, threadId: id });
export type DeliveryDestination = z.infer<typeof deliveryDestinationSchema>;
export const deliverySchema = z.strictObject({ messageId: id, destinationSessionId: id, action: z.enum(['send-comments', 'revise-selection']), contextHash: hash, destinationGeneration: id.optional(), destination: deliveryDestinationSchema.optional() });
export type DeliveryDescriptor = z.infer<typeof deliverySchema>;
export const feedbackContextSchema = z.strictObject({ schemaVersion: z.literal(1), canvasId: id, subjectRevision: id,
  selection: z.strictObject({ nodeId: id, subjectRevision: id }).nullable(), threads: z.array(annotationSchema).max(256),
  // The requested action. Absent on contexts frozen before it was recorded.
  action: z.enum(['send-comments', 'revise-selection']).optional(),
  // The retained checkpoint of the subject revision, when one exists: a comp's comments name the revision they review.
  checkpointId: id.optional() });
export type FeedbackContext = z.infer<typeof feedbackContextSchema>;
export const feedbackCommandSchema = z.strictObject({ kind: z.literal('feedback.send'), eventId: id, actorId: id,
  descriptor: deliverySchema, context: feedbackContextSchema });
export type FeedbackCommand = z.infer<typeof feedbackCommandSchema>;
export const deliveryStatusSchema = z.enum(['queued', 'attempting', 'delivered', 'acknowledged', 'failed', 'uncertain']);
export const engineCommandSchema = z.union([commandSchema, checkpointCommandSchema, restoreCommandSchema, historyCommandSchema, forkCommandSchema, annotationCommandSchema, feedbackCommandSchema]);
export type EngineCommand = z.infer<typeof engineCommandSchema>;
export const engineQuerySchema = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('annotation.list') }),
  z.strictObject({ kind: z.literal('feedback.list') }),
  z.strictObject({ kind: z.literal('history.list'), scopeId: id }),
  z.strictObject({ kind: z.literal('history.preview'), request: historyRequestSchema }),
  z.strictObject({ kind: z.literal('checkpoint.list') }),
  z.strictObject({ kind: z.literal('checkpoint.inspect'), checkpointId: id }),
  z.strictObject({ kind: z.literal('checkpoint.export'), checkpointId: id, player: z.boolean().optional() }),
  z.strictObject({ kind: z.literal('render.static'), screen: id, viewport: id }),
  z.strictObject({ kind: z.literal('scope.inspect'), scopeId: id }),
  z.strictObject({ kind: z.literal('restore.preview'), request: restoreRequestSchema }),
]);
export type EngineQuery = z.infer<typeof engineQuerySchema>;
export const conflictSchema = z.strictObject({ code: z.enum(['stale', 'identity', 'ownership', 'dependency', 'missing-parent']), nodeIds: z.array(id), explanation: z.string() });
export type Conflict = z.infer<typeof conflictSchema>;
export const restorePlanSchema = z.strictObject({ request: restoreRequestSchema, operations: z.array(operationSchema), conflicts: z.array(conflictSchema), beforeHash: hash, afterHash: hash, affectedIds: z.array(id), dependencyHash: hash,
  // The IDs this rollback frees (leaves out of the tombstones). Absent on plans recorded before rollbacks freed IDs: those replay with the old rule, every removed ID tombstoned.
  released: z.array(id).optional() });
export type RestorePlan = z.infer<typeof restorePlanSchema>;
export const resourceReferenceSchema = z.strictObject({ resourceId: id, version: id, hash });
export const actionReferenceSchema = z.strictObject({ actionId: id, version: id });
export const resourceSchema = z.strictObject({ ...resourceReferenceSchema.shape, kind: z.enum(['component', 'asset', 'font', 'tokens', 'provider', 'kit', 'engine']), dependencies: z.array(resourceReferenceSchema), blobHash: hash.optional(), byteLength: seq.optional() }).refine(r => (r.blobHash === undefined) === (r.byteLength === undefined), 'blob address and byte length must be supplied together');
export const actionSchema = z.strictObject({ ...actionReferenceSchema.shape, kind: z.enum(['local', 'submit', 'send-comments', 'revise-selection']), resource: resourceReferenceSchema.nullable() });
export type Resource = z.infer<typeof resourceSchema>;
export type Action = z.infer<typeof actionSchema>;
export const feedbackSchema = z.strictObject({ threadId: id, nodeId: id, subjectRevision: id, text: z.string(), status: z.enum(['open', 'resolved']), fallback: z.strictObject({ label: z.string(), ancestry: z.array(id), cropHash: hash.nullable() }) });
export type Feedback = z.infer<typeof feedbackSchema>;
export const leaseSchema = z.strictObject({ instanceId: id, generation: id });
export type EngineLease = z.infer<typeof leaseSchema>;
/** `journalDigest` names the journal prefix the snapshot stands for; native binds it into the seal it computes when this ref arrives on an authorized append. */
export const snapshotRefSchema = z.strictObject({ hash, engineVersion: id, schemaVersion: z.literal(1), journalDigest: hash.optional() });
export type SnapshotRef = z.infer<typeof snapshotRefSchema>;
export const storedEventSchema = z.strictObject({ seq: seq.positive(), body: jsonSchema });
export type StoredEvent = z.infer<typeof storedEventSchema>;
export type PendingEvent = { body: Json };
/** One append names at most this many blobs. Native storage enforces the same bound (CanvasAppendRequest), so TypeScript refuses first and cleanly. */
export const MAX_APPEND_BLOB_REFS = 1024;
/** Recovery reads the journal in pages of at most this many events (native also caps a page's bytes). */
export const RECOVERY_PAGE_EVENTS = 128;
export const appendRequestSchema = z.strictObject({ canvasId: id, lease: leaseSchema, requestId: id, command: jsonSchema, requestHash: hash, expectedSeq: seq, events: z.array(z.strictObject({ body: jsonSchema })).min(1), snapshot: snapshotRefSchema.nullable(), blobRefs: z.array(hash).max(MAX_APPEND_BLOB_REFS), deliveries: z.array(deliverySchema), deliveryIntents: z.array(z.string().min(1).max(512)).optional() });
export type AppendRequest = z.infer<typeof appendRequestSchema>;
export const commitAckSchema = z.strictObject({ firstSeq: seq.positive(), lastSeq: seq.positive(), duplicate: z.boolean() }).refine(a => a.lastSeq >= a.firstSeq);
export type CommitAck = z.infer<typeof commitAckSchema>;
/** `snapshot.sealed` is true only when native verified the snapshot's seal on this load; absent means unsealed, and the engine then replays the whole journal. */
export const recoveryBundleSchema = z.strictObject({ lastSeq: seq, snapshot: z.strictObject({ throughSeq: seq, ref: snapshotRefSchema, sealed: z.boolean().optional() }).nullable(), events: z.array(storedEventSchema) });
export type RecoveryBundle = z.infer<typeof recoveryBundleSchema>;
export interface CanvasHost {
  /** The journal header: head sequence and latest snapshot reference. A host MAY include leading events; recovery pages the rest. */
  load(canvasId: string, lease: EngineLease): Promise<RecoveryBundle>;
  /** Up to `limit` committed events with seq > `after`, in order, bounded by the host in bytes too. Never empty below the head. */
  readEvents(canvasId: string, after: number, limit: number): Promise<StoredEvent[]>;
  /** Recovery heartbeat: tells the host replay is still advancing, and gives it the chance to refuse (revoked lease). */
  progress?(canvasId: string, seq: number): Promise<void>;
  append(request: AppendRequest): Promise<CommitAck>;
  /** Records (and has native seal) a snapshot of the head without appending an event. Refused unless `throughSeq` is still the head and the writer's lease is current. Optional: a host without it keeps the snapshot for the next commit. */
  recordSnapshot?(canvasId: string, input: { throughSeq: number; ref: SnapshotRef }): Promise<void>;
  putBlob(canvasId: string, bytes: Uint8Array): Promise<string>;
  getBlob(canvasId: string, hash: string): Promise<Uint8Array>;
  deliveryStatus(canvasId: string, messageId: string): Promise<'queued' | 'attempting' | 'delivered' | 'acknowledged' | 'failed' | 'uncertain'>;
}
export const semanticSchemas = {
  node: nodeSchema, document: documentSchema, command: commandSchema, operation: operationSchema,
  revision: revisionSchema, scopedHistory: scopedHistorySchema, checkpoint: checkpointSchema,
  restoreRequest: restoreRequestSchema, restorePlan: restorePlanSchema, conflict: conflictSchema,
  resource: resourceSchema, resourceReference: resourceReferenceSchema, action: actionSchema,
  actionReference: actionReferenceSchema, feedback: feedbackSchema,
};
// Persisted semantic records carry a version even when nested types do not.
export function versionedSchema<K extends keyof typeof semanticSchemas>(kind: K) {
  return z.strictObject({ schemaVersion: z.literal(1), engineVersion: z.literal(ENGINE_VERSION), kind: z.literal(kind), value: semanticSchemas[kind] });
}
