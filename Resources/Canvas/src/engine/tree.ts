import { documentSchema } from './protocol.ts';
import type { DocumentState, PreviewNode } from './protocol.ts';
import { canonical, encodeString, sha256Hex } from './hash.ts';
import { perfStats } from './stats.ts';
/**
 * Structural sharing for document states, so an edit costs what it changes rather than the size of the document.
 *
 * A state the engine produced (or adopted from validated input) is *trusted*: its `nodes` record, every node, and its
 * `tombstones` array are deeply frozen, which makes "validated once" a fact that cannot go stale, and the state is
 * registered here under its `nodes` record. A trusted state carries a `TreeIndex`:
 *  - `parents`: child id -> parent id, replacing `parentOf` scans and subtree walks for scope and cycle checks;
 *  - `pieces`: each node's subtree encoded exactly as `canonical` encodes the nested `{id,type,props,children}` tree;
 *  - `hashes`: sha256 of a piece, i.e. `hashScope` for that node.
 * A command copies the three maps and deletes the entries on the ancestor path of every node it changes; untouched
 * subtrees keep their pieces and hashes. Nothing here is consulted for a state that is not registered: such a state
 * (initial state, import, restore or history result, anything a caller built) is fully validated and copied in first.
 */
export type TreeIndex = { parents: Map<string, string>; pieces: Map<string, string>; hashes: Map<string, string> };
type Trust = { rootId: string; tombstones: readonly string[]; sorted: boolean; index: TreeIndex };
const trusted = new WeakMap<object, Trust>();
const HEADER = new Set(['documentId', 'revision', 'branchId', 'rootId', 'nodes', 'tombstones']);
const nonEmpty = (v: unknown) => typeof v === 'string' && v.length > 0;
/** The trust record for `state`, only if its top level still matches what was registered (same root, same tombstones, no extra keys). */
export function trustOf(state: DocumentState): Trust | undefined {
  const t = trusted.get(state.nodes);
  if (!t || t.rootId !== state.rootId || t.tombstones !== state.tombstones) return undefined;
  const keys = Object.keys(state);
  if (keys.length !== HEADER.size || !keys.every(k => HEADER.has(k)) || !nonEmpty(state.documentId) || !nonEmpty(state.revision) || !nonEmpty(state.branchId) || !nonEmpty(state.rootId)) return undefined;
  return Object.hasOwn(state.nodes, state.rootId) ? t : undefined;
}
export const isTrusted = (state: DocumentState) => trustOf(state) !== undefined;
export function deepFreeze<T>(value: T): T {
  if (value === null || typeof value !== 'object' || Object.isFrozen(value)) return value;
  Object.freeze(value);
  for (const key of Reflect.ownKeys(value)) deepFreeze((value as Record<PropertyKey, unknown>)[key]);
  return value;
}
export function buildParents(nodes: Record<string, PreviewNode>): Map<string, string> {
  const parents = new Map<string, string>();
  for (const [id, node] of Object.entries(nodes)) for (const child of node.children) parents.set(child, id);
  return parents;
}
const tombstoneSets = new WeakMap<readonly string[], Set<string>>();
/** Membership in a frozen tombstone list, built once per list. */
export function tombstoneSet(tombstones: readonly string[]): Set<string> {
  let set = tombstoneSets.get(tombstones);
  if (!set) { set = new Set(tombstones); tombstoneSets.set(tombstones, set); }
  return set;
}
export const isSorted = (values: readonly string[]) => values.every((v, i) => i === 0 || values[i - 1] <= v);
/** Registers a state whose parts the caller has frozen (and, for a state that was not built by `reduce`, validated). */
export function register(state: DocumentState, index: TreeIndex, sorted = true) {
  trusted.set(state.nodes, { rootId: state.rootId, tombstones: state.tombstones, sorted, index });
}
/**
 * A trusted private copy of a fully validated state. The caller keeps its own object: nothing the engine holds shares
 * a node with it, so later edits to the caller's copy cannot reach an engine state, and vice versa.
 */
export function adopt(validated: DocumentState): DocumentState {
  const copy = documentSchema.parse(structuredClone(validated));
  deepFreeze(copy.nodes); deepFreeze(copy.tombstones);
  register(copy, { parents: buildParents(copy.nodes), pieces: new Map(), hashes: new Map() }, isSorted(copy.tombstones));
  return copy;
}
// Built on first use: hash.ts re-exports this module, so its own tables do not exist yet while this one is being evaluated.
let keyEncodings: [string, string, string, string] | undefined;
/** `canonical({ id, type, props, children })` for a node whose children are already encoded: keys sort as children, id, props, type. */
export function encodeNode(node: Pick<PreviewNode, 'id' | 'type' | 'props'>, kids: string[]): string {
  perfStats.scopeNodesEncoded++;
  const [K_CHILDREN, K_ID, K_PROPS, K_TYPE] = keyEncodings ??= [encodeString('children'), encodeString('id'), encodeString('props'), encodeString('type')];
  return 'o4:' + K_CHILDREN + `a${kids.length}:` + kids.join('') + K_ID + encodeString(node.id) + K_PROPS + canonical(node.props) + K_TYPE + encodeString(node.type);
}
function piece(nodes: Record<string, PreviewNode>, index: TreeIndex, id: string): string {
  const known = index.pieces.get(id);
  if (known !== undefined) return known;
  const node = nodes[id], text = encodeNode(node, node.children.map(child => piece(nodes, index, child)));
  index.pieces.set(id, text); return text;
}
function walk(nodes: Record<string, PreviewNode>, id: string, path: Set<string>): string {
  if (!Object.hasOwn(nodes, id) || path.has(id)) throw new Error('invalid scope graph');
  const node = nodes[id];
  path.add(id);
  const text = encodeNode(node, node.children.map(child => walk(nodes, child, path)));
  path.delete(id); return text;
}
/** sha256 of the canonical encoding of the nested subtree at `nodeId`. A trusted state answers from its caches; any other is walked. */
export function hashScope(state: DocumentState, nodeId: string): string {
  const t = trustOf(state);
  if (!t) return sha256Hex(walk(state.nodes, nodeId, new Set()));
  if (!Object.hasOwn(state.nodes, nodeId)) throw new Error('invalid scope graph');
  let hash = t.index.hashes.get(nodeId);
  if (hash === undefined) { hash = sha256Hex(piece(state.nodes, t.index, nodeId)); t.index.hashes.set(nodeId, hash); }
  return hash;
}
