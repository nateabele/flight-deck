import { z } from 'zod';
import { checkpointSchema, nodeSchema, interactionSnapshotSchema, losslessRecord } from './protocol.ts';
import type { DocumentState, InteractionSnapshot, Json, PreviewNode } from './protocol.ts';
import { descendants, fail, validateDocument } from './model.ts';
import { hashJson, hashScope } from './hash.ts';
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
export type HydratedCheckpoint = { checkpoint: CheckpointRecord; nodes: Record<string, PreviewNode>; dependencies: DependencySnapshot; interaction: InteractionSnapshot | null; };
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
export async function loadCheckpoint(input: CheckpointRecord, read: (hash: string) => Promise<Uint8Array>): Promise<HydratedCheckpoint> {
  const checkpoint = checkpointRecordSchema.parse(input);
  const readJSON = async (hash: string) => { const bytes = await read(hash); if (hashBytes(bytes) !== hash) fail('hash', 'checkpoint blob bytes differ'); return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes)); };
  const { manifestBlobHash, ...metadata } = checkpoint;
  if (hashJson(await readJSON(manifestBlobHash)) !== hashJson(metadata)) fail('hash', 'checkpoint manifest differs');
  const dependencies = validateDependencies(await readJSON(checkpoint.dependencyBlobHash));
  if (dependencyHash(dependencies) !== checkpoint.dependencyHash) fail('hash', 'checkpoint dependency hash differs');
  for (const resource of dependencies.resources) if (resource.blobHash) {
    const bytes = await read(resource.blobHash);
    if (bytes.length !== resource.byteLength || hashBytes(bytes) !== resource.blobHash) fail('hash', 'resource content differs');
  }
  if (dependencies.kit) for (const pin of validateKitManifest(dependencies.kit, 'retained').resources) {
    const bytes = await read(pin.blobHash);
    if (bytes.length !== pin.byteLength || hashBytes(bytes) !== pin.blobHash) fail('hash', 'resource blob differs');
  }
  const nodes: Record<string, PreviewNode> = Object.create(null), visiting = new Set<string>();
  const visit = async (id: string) => {
    const ref = checkpoint.nodes[id];
    if (!ref || visiting.has(id) || Object.hasOwn(nodes, id)) fail('identity', 'checkpoint tree has missing/duplicate ownership');
    visiting.add(id);
    const body = storedNodeSchema.parse(await readJSON(ref.blobHash));
    if (body.node.id !== id || body.node.children.length || hashJson(body) !== ref.hash) fail('hash', 'checkpoint node semantic hash differs');
    nodes[id] = { ...body.node, children: body.children.map(c => c.id) };
    for (const child of body.children) { if (hashJson(checkpoint.nodes[child.id] ?? null) !== hashJson({ hash: child.hash, blobHash: child.blobHash })) fail('hash', 'Merkle edge differs'); await visit(child.id); }
    visiting.delete(id);
  };
  await visit(checkpoint.scopeId);
  if (Object.keys(nodes).length !== Object.keys(checkpoint.nodes).length) fail('identity', 'unreachable checkpoint nodes');
  const scopedState: DocumentState = { documentId: checkpoint.documentId, revision: checkpoint.revision, branchId: checkpoint.branchId, rootId: checkpoint.scopeId, nodes, tombstones: [] };
  validateDocument(scopedState);
  if (hashScope(scopedState, checkpoint.scopeId) !== checkpoint.treeHash) fail('hash', 'checkpoint subtree hash differs');
  const interaction = checkpoint.interactionBlobHash ? interactionSnapshotSchema.parse(await readJSON(checkpoint.interactionBlobHash)) : null;
  if ((interaction ? hashJson(interaction) : null) !== checkpoint.interactionSnapshotHash) fail('hash', 'interaction semantic hash differs');
  if (interaction) validateInteraction(interaction, scopedState, checkpoint.scopeId);
  return { checkpoint, nodes, dependencies, interaction };
}
