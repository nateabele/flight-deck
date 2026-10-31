import { z } from 'zod';
import { jsonSchema, losslessRecord } from '../engine/protocol.ts';
import type { Command, Json, Operation } from '../engine/protocol.ts';
import { CanvasError } from '../engine/model.ts';
// Compact producer records: short verbs, nested `kids`, and an envelope filled from the
// stream context. Expansion is deterministic and produces an ordinary engine Command,
// so the engine validates, hashes and journals exactly what a full command would.
// A record's `id` is the command's eventId and transactionId, so a retry reuses it.
export const MAX_EXPANDED_OPERATIONS = 2048;
const id = z.string().min(1).max(256);
const props = losslessRecord(jsonSchema);
export type CompactNode = { id: string; type: string; props?: Record<string, Json>; kids?: (CompactNode | string)[] };
const nodeSchema: z.ZodType<CompactNode | string> = z.lazy(() => z.union([z.string(),
  z.strictObject({ id, type: id, props: props.optional(), kids: z.array(nodeSchema).optional() })]));
const opSchema = z.discriminatedUnion('op', [
  z.strictObject({ op: z.literal('add'), to: id, id, type: id, props: props.optional(), kids: z.array(nodeSchema).optional(), before: id.nullable().optional() }),
  z.strictObject({ op: z.literal('set'), id, props: props.optional(), unset: z.array(id).optional() })
    .refine(o => o.props !== undefined || (o.unset?.length ?? 0) > 0, 'set needs props or unset'),
  z.strictObject({ op: z.literal('text'), id, text: z.string() }),
  z.strictObject({ op: z.literal('move'), id, to: id, before: id.nullable().optional() }),
  z.strictObject({ op: z.literal('del'), id }),
  z.strictObject({ op: z.literal('type'), id, type: id }),
]);
export type CompactOp = z.infer<typeof opSchema>;
export const compactRecordSchema = z.strictObject({ id, ops: z.array(opSchema).min(1).max(512), scope: id.optional(), at: id.optional(), actor: id.optional() });
export type CompactRecord = z.infer<typeof compactRecordSchema>;
export type CompactContext = { actorId: string; scopeId: string; branchId: string; baseRevision: string };
export function parseCompactRecord(input: unknown): CompactRecord {
  const parsed = compactRecordSchema.safeParse(input);
  if (!parsed.success) throw new CanvasError('invalid_compact', parsed.error.issues.slice(0, 3).map(i => `${i.path.join('.') || 'record'}: ${i.message}`).join('; '));
  return parsed.data;
}
function insertOps(parent: string, before: string | null, node: CompactNode | string, index: number, out: Operation[]) {
  // A bare string kid is a literal text node with a deterministic, replaceable ID.
  const full: CompactNode = typeof node === 'string' ? { id: `${parent}~${index}`, type: 'text', props: { text: node } } : node;
  out.push({ op: 'insert', parentId: parent, beforeId: before, node: { id: full.id, type: full.type, props: structuredClone(full.props ?? {}), children: [] } });
  full.kids?.forEach((kid, i) => insertOps(full.id, null, kid, i, out));
}
export function expandRecord(input: CompactRecord, context: CompactContext): Command {
  const record = parseCompactRecord(input), operations: Operation[] = [];
  for (const op of record.ops) {
    if (op.op === 'add') insertOps(op.to, op.before ?? null, { id: op.id, type: op.type, props: op.props, kids: op.kids }, 0, operations);
    else if (op.op === 'set') operations.push({ op: 'setProps', nodeId: op.id, set: structuredClone(op.props ?? {}), unset: op.unset ?? [] });
    else if (op.op === 'text') operations.push({ op: 'text', nodeId: op.id, text: op.text });
    else if (op.op === 'move') operations.push({ op: 'move', nodeId: op.id, parentId: op.to, beforeId: op.before ?? null });
    else if (op.op === 'del') operations.push({ op: 'remove', nodeId: op.id });
    else operations.push({ op: 'setType', nodeId: op.id, type: op.type });
    if (operations.length > MAX_EXPANDED_OPERATIONS) throw new CanvasError('invalid_compact', `too many operations after expansion (limit ${MAX_EXPANDED_OPERATIONS})`);
  }
  return { eventId: record.id, actorId: record.actor ?? context.actorId, scopeId: record.scope ?? context.scopeId, branchId: context.branchId,
    baseRevision: record.at ?? context.baseRevision, transactionId: record.id, operations };
}
/** One-node delta: set the given props; an `undefined` value unsets the prop. */
export function deltaRecord(recordId: string, nodeId: string, changes: Record<string, Json | undefined>): CompactRecord {
  const set: Record<string, Json> = {}, unset: string[] = [];
  for (const [key, value] of Object.entries(changes)) { if (value === undefined) unset.push(key); else set[key] = value; }
  return { id: recordId, ops: [{ op: 'set', id: nodeId, ...(Object.keys(set).length ? { props: set } : {}), ...(unset.length ? { unset } : {}) }] };
}
// Three-stage generation. Stage 1 inserts containers with layout props only, stage 2 fills in
// leaf content, stage 3 applies visual polish as small property deltas. Each stage is a run
// of small valid transactions and every intermediate document renders.
const layoutKeys = new Set(['gap', 'padding', 'width', 'height', 'minWidth', 'minHeight', 'alignment', 'distribution']);
const polishKeys = new Set(['style', 'role', 'appearance', 'accent', 'osProfile', 'controlSize', 'disabled', 'enabled', 'windowActive', 'reducedMotion', 'reducedTransparency', 'focused', 'pressed', 'help']);
export type Stages = { skeleton: CompactRecord[]; content: CompactRecord[]; polish: CompactRecord[] };
export function generateStages(tree: CompactNode, options: { parent: string; prefix: string; polishBatch?: number }): Stages {
  const split = (source: Record<string, Json> | undefined, wanted: (key: string) => boolean) => {
    const out: Record<string, Json> = {};
    for (const [key, value] of Object.entries(source ?? {})) if (wanted(key)) Object.defineProperty(out, key, { value, enumerable: true, writable: true, configurable: true });
    return out;
  };
  const isContainer = (node: CompactNode | string): node is CompactNode => typeof node !== 'string' && node.kids !== undefined;
  const skeleton: CompactOp[] = [], content: CompactRecord[] = [], polish: { id: string; props: Record<string, Json> }[] = [];
  const nodeId = (node: CompactNode | string, parent: string, index: number) => typeof node === 'string' ? `${parent}~${index}` : node.id;
  const visit = (node: CompactNode, parent: string, before: string | null) => {
    skeleton.push({ op: 'add', to: parent, id: node.id, type: node.type, props: split(node.props, k => layoutKeys.has(k)), ...(before ? { before } : {}) });
    const visual = split(node.props, k => polishKeys.has(k));
    if (Object.keys(visual).length) polish.push({ id: node.id, props: visual });
    const kids = node.kids ?? [], leaves: CompactOp[] = [];
    // Everything that is neither layout nor polish (a title, a selected value) follows in content.
    const rest = split(node.props, k => !layoutKeys.has(k) && !polishKeys.has(k));
    if (Object.keys(rest).length) leaves.push({ op: 'set', id: node.id, props: rest });
    kids.forEach((kid, index) => {
      if (isContainer(kid)) { visit(kid, node.id, null); return; }
      // Existing containers hold their place, so each leaf goes before the next container.
      const next = kids.slice(index + 1).find(isContainer);
      const full: CompactNode = typeof kid === 'string' ? { id: nodeId(kid, node.id, index), type: 'text', props: { text: kid } } : kid;
      leaves.push({ op: 'add', to: node.id, id: full.id, type: full.type, props: split(full.props, k => !polishKeys.has(k)), ...(next ? { before: next.id } : {}) });
      const leafVisual = split(full.props, k => polishKeys.has(k));
      if (Object.keys(leafVisual).length) polish.push({ id: full.id, props: leafVisual });
    });
    if (leaves.length) content.push({ id: `${options.prefix}-content-${content.length + 1}`, ops: leaves });
  };
  visit(tree, options.parent, null);
  const batch = Math.max(1, options.polishBatch ?? 8);
  const polishRecords: CompactRecord[] = [];
  for (let i = 0; i < polish.length; i += batch) polishRecords.push({ id: `${options.prefix}-polish-${polishRecords.length + 1}`, ops: polish.slice(i, i + batch).map(p => ({ op: 'set' as const, id: p.id, props: p.props })) });
  return { skeleton: skeleton.map((op, i) => ({ id: `${options.prefix}-skeleton-${i + 1}`, ops: [op] })), content, polish: polishRecords };
}
// One `stages` record carries a whole screen. The stream expands it into the three stages below
// and commits each resulting record separately, so the producer emits the tree once and the
// canvas still shows skeleton, then content, then polish. Record IDs derive from the parent ID,
// so a retry of the same line is idempotent.
export const MAX_STAGED_NODES = 512;
export const stagesRecordSchema = z.strictObject({ id, stages: z.strictObject({ to: id, tree: z.strictObject({ id, type: id, props: props.optional(), kids: z.array(nodeSchema).optional() }), polishBatch: z.number().int().min(1).max(32).optional() }) });
export type StagesRecord = z.infer<typeof stagesRecordSchema>;
export type Stage = 'skeleton' | 'content' | 'polish';
function countNodes(node: CompactNode | string): number { return typeof node === 'string' ? 1 : 1 + (node.kids ?? []).reduce((n, kid) => n + countNodes(kid), 0); }
export function expandStagesRecord(input: unknown): { stage: Stage; record: CompactRecord }[] {
  const parsed = stagesRecordSchema.safeParse(input);
  if (!parsed.success) throw new CanvasError('invalid_compact', parsed.error.issues.slice(0, 3).map(i => `${i.path.join('.') || 'record'}: ${i.message}`).join('; '));
  const { id: prefix, stages } = parsed.data;
  if (countNodes(stages.tree as CompactNode) > MAX_STAGED_NODES) throw new CanvasError('invalid_compact', `a stages record holds at most ${MAX_STAGED_NODES} nodes`);
  const built = generateStages(stages.tree as CompactNode, { parent: stages.to, prefix, polishBatch: stages.polishBatch });
  return (['skeleton', 'content', 'polish'] as const).flatMap(stage => built[stage].map(record => ({ stage, record })));
}
