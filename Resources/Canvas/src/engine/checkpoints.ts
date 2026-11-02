import { z } from 'zod';
import { checkpointSchema, nodeSchema, interactionSnapshotSchema, losslessRecord } from './protocol.ts';
import type { DocumentState, InteractionSnapshot, Json, PreviewNode } from './protocol.ts';
import { descendants, fail, validateDocument } from './model.ts';
import { hashJson, hashScope, sha256Hex } from './hash.ts';
import { deepFreeze, encodeNode } from './tree.ts';
import { declarationIssue } from './screens.ts';
import { hashBytes } from '../host/storage.ts';
import { dependencyHash, validateDependencies, inheritedContext } from './dependencies.ts';
import type { DependencySnapshot, DependencySnapshotInput } from './dependencies.ts';
import { validateKitManifest } from '../kit/resources.ts';
import { canonicalType } from '../kit/catalog.ts';

const hash = z.string().regex(/^[a-f0-9]{64}$/);
const refSchema = z.strictObject({ hash, blobHash: hash });
export const checkpointRecordSchema = checkpointSchema.extend({ documentId: z.string().min(1),
  nodes: losslessRecord(refSchema), dependencyBlobHash: hash, interactionBlobHash: hash.nullable(), manifestBlobHash: hash });
export type CheckpointRecord = z.infer<typeof checkpointRecordSchema>;
/** `treeHashes` (every scope's tree hash, when the checkpoint was loaded) spares the history projection re-hashing each scope's subtree. */
export type HydratedCheckpoint = { checkpoint: CheckpointRecord; nodes: Record<string, PreviewNode>; dependencies: DependencySnapshot; interaction: InteractionSnapshot | null; treeHashes?: Map<string, string>; };
export type BlobWrite = { hash: string; bytes: Uint8Array; };
const storedNodeSchema = z.strictObject({ schemaVersion: z.literal(1), node: nodeSchema, children: z.array(z.strictObject({ id: z.string(), ...refSchema.shape })) });
// Sort object keys for byte sharing too; semantic equality must not depend on prop insertion order.
export function jsonBytes(value: unknown): Uint8Array {
  return new TextEncoder().encode(JSON.stringify(value, (_key, v) => {
    if (!v || typeof v !== 'object' || Array.isArray(v)) return v;
    return Object.fromEntries(Object.keys(v).sort().map(key => [key, v[key]]));
  }));
}
function blob(value: unknown): BlobWrite { const bytes = jsonBytes(value); return { hash: hashBytes(bytes), bytes }; }
export function validateInteraction(snapshot: InteractionSnapshot, state: DocumentState, scopeId: string, checkRevision = true) {
  if (checkRevision && snapshot.revision !== state.revision) fail('stale', 'capture must match the applied checkpoint revision');
  const allowed = descendants(state, scopeId), seen = new Set<string>();
  for (const control of snapshot.controls) {
    const node = state.nodes[control.nodeId];
    if (!allowed.has(control.nodeId) || seen.has(control.nodeId) || !supportsCapture(node) || control.identity !== captureIdentity(node) || (typeof control.value === 'boolean') !== ['Toggle', 'Checkbox'].includes(canonicalType(node.type))) fail('privacy', 'unsupported, private or mismatched captured control');
    seen.add(control.nodeId);
  }
}
export function captureIdentity(node: PreviewNode): string { return JSON.stringify([canonicalType(node.type), node.props.inputType ?? '', node.props.bindingId ?? null, node.props.serializerVersion ?? 1, node.props.captureValue ?? false, node.props.private ?? false]); }
export function supportsCapture(node: PreviewNode): boolean {
  return node.props.captureValue === true && node.props.private !== true && (node.props.serializerVersion ?? 1) === 1 &&
    ['TextField', 'SearchField', 'TextEditor', 'Toggle', 'Checkbox', 'Picker', 'PopUpButton', 'Slider', 'Stepper'].includes(canonicalType(node.type)) &&
    !['password', 'file', 'hidden'].includes(String(node.props.inputType ?? 'text'));
}
export type CheckpointOptions = { id: string; label: string; parentCheckpointId: string | null; seq: number; dependencies: DependencySnapshotInput; interaction?: InteractionSnapshot | null; };
export function captureCheckpoint(state: DocumentState, scopeId: string, options: CheckpointOptions): { checkpoint: CheckpointRecord; hydrated: HydratedCheckpoint; blobs: BlobWrite[]; } {
  validateDocument(state);
  const dependencies = validateDependencies(options.dependencies), interaction = options.interaction ? interactionSnapshotSchema.parse(structuredClone(options.interaction)) : null;
  dependencies.inheritedContext = inheritedContext(state, scopeId);
  dependencies.schemaVersion = 2;
  if (interaction) validateInteraction(interaction, state, scopeId);
  const nodes: HydratedCheckpoint['nodes'] = Object.create(null), refs: CheckpointRecord['nodes'] = Object.create(null), blobs: BlobWrite[] = [];
  const visit = (id: string): { hash: string; blobHash: string } => {
    const node = state.nodes[id];
    const children = node.children.map(child => ({ id: child, ...visit(child) }));
    const body = { schemaVersion: 1, node: { ...node, children: [] }, children };
    const stored = blob(body); blobs.push(stored); nodes[id] = structuredClone(node);
    return refs[id] = { hash: hashJson(body as Json), blobHash: stored.hash };
  };
  visit(scopeId);
  const depBlob = blob(dependencies), uiBlob = interaction ? blob(interaction) : null;
  const metadata = { id: options.id, label: options.label, scopeId, parentCheckpointId: options.parentCheckpointId, branchId: state.branchId,
    documentId: state.documentId, revision: state.revision, seq: options.seq, treeHash: hashScope(state, scopeId),
    dependencyHash: dependencyHash(dependencies), interactionSnapshotHash: interaction ? hashJson(interaction) : null,
    nodes: refs, dependencyBlobHash: depBlob.hash, interactionBlobHash: uiBlob?.hash ?? null };
  const manifest = blob(metadata); blobs.push(depBlob, manifest); if (uiBlob) blobs.push(uiBlob);
  const checkpoint = checkpointRecordSchema.parse({ ...metadata, manifestBlobHash: manifest.hash });
  return { checkpoint, hydrated: { checkpoint, nodes, dependencies, interaction }, blobs };
}
export function createCheckpoint(state: DocumentState, scopeId: string, options: CheckpointOptions): CheckpointRecord { return captureCheckpoint(state, scopeId, options).checkpoint; }
export function checkpointBlobRefs(checkpoint: HydratedCheckpoint): string[] {
  const c = checkpoint.checkpoint, kit = checkpoint.dependencies.kit ? validateKitManifest(checkpoint.dependencies.kit, 'retained') : null;
  return [...new Set([c.manifestBlobHash, c.dependencyBlobHash, ...Object.values(c.nodes).map(n => n.blobHash),
    ...(c.interactionBlobHash ? [c.interactionBlobHash] : []), ...(kit?.resources.map(p => p.blobHash) ?? []), ...checkpoint.dependencies.resources.flatMap(r => r.blobHash ? [r.blobHash] : [])])];
}
const pendingCheckpoints = new WeakSet<object>();
const LAZY_FIELDS = ['nodes', 'dependencies', 'interaction', 'treeHashes'] as const;
/**
 * A checkpoint whose record is known (it came from a journal event the sealed snapshot's digest covers) but whose blobs have not been read and
 * verified yet. Its record is real; every field that comes out of a blob refuses with `verifying` until `settleCheckpoint` installs what
 * `loadCheckpoint` verified, so nothing unverified can be read, and the same object is what every holder of it sees afterwards.
 */
export function pendingCheckpoint(record: CheckpointRecord): HydratedCheckpoint {
  const refuse = (): never => fail('verifying', `checkpoint ${record.id} is still being verified`);
  const placeholder = { checkpoint: record } as HydratedCheckpoint;
  for (const key of LAZY_FIELDS) Object.defineProperty(placeholder, key, { get: refuse, enumerable: true, configurable: true });
  pendingCheckpoints.add(placeholder);
  return placeholder;
}
export function settleCheckpoint(placeholder: HydratedCheckpoint, loaded: HydratedCheckpoint) {
  for (const key of LAZY_FIELDS) Object.defineProperty(placeholder, key, { value: loaded[key], enumerable: true, writable: true, configurable: true });
  pendingCheckpoints.delete(placeholder);
}
export const isPendingCheckpoint = (checkpoint: HydratedCheckpoint) => pendingCheckpoints.has(checkpoint);
/** Structural equality of two JSON values: what equal canonical encodings mean, without encoding either. */
function jsonEqual(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (typeof a !== 'object' || typeof b !== 'object' || a === null || b === null || Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a)) return a.length === (b as unknown[]).length && a.every((item, i) => jsonEqual(item, (b as unknown[])[i]));
  const keys = Object.keys(a);
  return keys.length === Object.keys(b).length && keys.every(key => Object.hasOwn(b, key) && jsonEqual((a as Record<string, unknown>)[key], (b as Record<string, unknown>)[key]));
}
/**
 * What one recovery has already proved about content-addressed blobs. A blob is named by the hash of its bytes, so once its bytes
 * hashed to its name (and its node body parsed and hashed to what a checkpoint's manifest claims) the same blob in any later checkpoint is
 * the same bytes: a journal of checkpoints that share most of their nodes reads and verifies each distinct blob once instead of once per checkpoint.
 * It lives for one recovery pass and is never shared between canvases.
 */
type KnownNode = { body: z.infer<typeof storedNodeSchema>; semanticHash: string; node?: PreviewNode; piece?: string; tree?: string };
export type BlobVerification = { lengths: Map<string, number>; nodes: Map<string, KnownNode> };
export const newBlobVerification = (): BlobVerification => ({ lengths: new Map(), nodes: new Map() });
export async function loadCheckpoint(input: CheckpointRecord, read: (hash: string) => Promise<Uint8Array>, shared?: BlobVerification): Promise<HydratedCheckpoint> {
  // Recovery passes records that already came out of the event envelope schema; parsing a thousand-node record a second time is not a check.
  const checkpoint = shared ? input : checkpointRecordSchema.parse(input), verified = shared ?? newBlobVerification();
  /** Reads `hash`, checks it is `byteLength` bytes that hash to their name, and remembers that for the rest of the recovery. */
  const verifyBlob = async (hash: string, byteLength: number | undefined, message: string) => {
    const known = verified.lengths.get(hash);
    if (known !== undefined) { if (known !== byteLength) fail('hash', message); return; }
    const bytes = await read(hash);
    if (bytes.length !== byteLength || hashBytes(bytes) !== hash) fail('hash', message);
    verified.lengths.set(hash, bytes.length);
  };
  const readJSON = async (hash: string) => { const bytes = await read(hash); if (hashBytes(bytes) !== hash) fail('hash', 'checkpoint blob bytes differ'); return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes)); };
  const { manifestBlobHash, ...metadata } = checkpoint;
  if (!jsonEqual(await readJSON(manifestBlobHash), metadata)) fail('hash', 'checkpoint manifest differs');
  const dependencies = validateDependencies(await readJSON(checkpoint.dependencyBlobHash));
  if (dependencyHash(dependencies) !== checkpoint.dependencyHash) fail('hash', 'checkpoint dependency hash differs');
  for (const resource of dependencies.resources) if (resource.blobHash) await verifyBlob(resource.blobHash, resource.byteLength, 'resource content differs');
  if (dependencies.kit) for (const pin of validateKitManifest(dependencies.kit, 'retained').resources) await verifyBlob(pin.blobHash, pin.byteLength, 'resource blob differs');
  // Blobs are read (and each distinct one proved) first, in order; nothing below awaits for a blob that is already known.
  const load = async (id: string) => {
    const ref = checkpoint.nodes[id];
    if (!ref) return;
    let known = verified.nodes.get(ref.blobHash);
    if (!known) {
      const parsed = storedNodeSchema.parse(await readJSON(ref.blobHash));
      known = { body: parsed, semanticHash: hashJson(parsed) }; verified.nodes.set(ref.blobHash, known);
    }
    return known;
  };
  const pending = [checkpoint.scopeId], reached = new Set<string>();
  for (let id = pending.pop(); id !== undefined; id = pending.pop()) {
    if (reached.has(id)) continue;
    reached.add(id);
    const known = await load(id);
    if (known) for (const child of known.body.children) pending.push(child.id);
  }
  const nodes: Record<string, PreviewNode> = Object.create(null), visiting = new Set<string>();
  const visit = (id: string) => {
    const ref = checkpoint.nodes[id];
    if (!ref || visiting.has(id) || Object.hasOwn(nodes, id)) fail('identity', 'checkpoint tree has missing/duplicate ownership');
    visiting.add(id);
    const known = verified.nodes.get(ref.blobHash)!, body = known.body;
    if (body.node.id !== id || body.node.children.length || known.semanticHash !== ref.hash) fail('hash', 'checkpoint node semantic hash differs');
    // The node as the document holds it, with its children, must satisfy the node schema (a text node has none). A blob is one node, once:
    // every checkpoint that names it holds that same node, frozen, so nothing writable is shared.
    if (!known.node) known.node = deepFreeze(nodeSchema.parse({ ...body.node, children: body.children.map(c => c.id) }));
    nodes[id] = known.node;
    for (const child of body.children) {
      // The edge a parent records must be exactly the node the checkpoint's own manifest lists for that child.
      const listed = Object.hasOwn(checkpoint.nodes, child.id) ? checkpoint.nodes[child.id] : null;
      if (!listed || listed.hash !== child.hash || listed.blobHash !== child.blobHash) fail('hash', 'Merkle edge differs');
      visit(child.id);
    }
    visiting.delete(id);
  };
  visit(checkpoint.scopeId);
  if (Object.keys(nodes).length !== Object.keys(checkpoint.nodes).length) fail('identity', 'unreachable checkpoint nodes');
  // What validating the whole scoped document would add to the per-node checks above: ownership and identity were proved by the walk, the node
  // schema per distinct blob, so only the screens declaration of the root (which depends on the whole tree) remains.
  const issue = declarationIssue(nodes[checkpoint.scopeId], nodes);
  if (issue) fail('screens', issue);
  // A node's blob names its children's blobs, so a blob fixes its whole subtree: the subtree's encoding and tree hash are computed once per distinct blob.
  const treeHashes = new Map<string, string>();
  const pieceOf = (id: string): string => {
    const known = verified.nodes.get(checkpoint.nodes[id].blobHash)!;
    return known.piece ??= encodeNode(known.body.node, known.body.children.map(child => pieceOf(child.id)));
  };
  for (const id of Object.keys(nodes)) {
    const known = verified.nodes.get(checkpoint.nodes[id].blobHash)!;
    treeHashes.set(id, known.tree ??= sha256Hex(pieceOf(id)));
  }
  if (treeHashes.get(checkpoint.scopeId) !== checkpoint.treeHash) fail('hash', 'checkpoint subtree hash differs');
  const scopedState: DocumentState = { documentId: checkpoint.documentId, revision: checkpoint.revision, branchId: checkpoint.branchId, rootId: checkpoint.scopeId, nodes, tombstones: [] };
  const interaction = checkpoint.interactionBlobHash ? interactionSnapshotSchema.parse(await readJSON(checkpoint.interactionBlobHash)) : null;
  if ((interaction ? hashJson(interaction) : null) !== checkpoint.interactionSnapshotHash) fail('hash', 'interaction semantic hash differs');
  if (interaction) validateInteraction(interaction, scopedState, checkpoint.scopeId);
  return { checkpoint, nodes, dependencies, interaction, treeHashes };
}
