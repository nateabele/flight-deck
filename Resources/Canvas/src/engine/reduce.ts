import { commandSchema, documentSchema } from './protocol.ts';
import type { Command, DocumentState, PreviewNode } from './protocol.ts';
import { fail, validateDocument } from './model.ts';
import { hashJson } from './hash.ts';
import { declarationIssue } from './screens.ts';
import { adopt, deepFreeze, hashScope, isTrusted, register, tombstoneSet, trustOf } from './tree.ts';
import { perfStats } from './stats.ts';
/**
 * One command applied to a document. Cost follows what the command changes (the touched nodes and their ancestors), not
 * the size of the document: the input is validated once (and only if it did not come from the engine), nodes are copied
 * on first write and shared otherwise, and subtree encodings and hashes survive on every untouched subtree (tree.ts).
 *
 * Every refusal is the one the whole-document version raised, in the same order: after each operation the nodes it
 * changed are re-checked against the node schema, and the screens declaration is re-checked, exactly where the old
 * per-operation `validateDocument` would have failed. The rest of that check (ownership, tombstones, key/id match) holds
 * by construction from a valid input, and test/reduce-equivalence.test.ts holds the two implementations to it.
 */
export function reduce(state: DocumentState, input: Command): DocumentState {
  perfStats.reduce++;
  validateDocument(state);
  const base = isTrusted(state) ? state : adopt(state), meta = trustOf(base)!;
  const command = commandSchema.parse(input);
  if (command.baseRevision !== state.revision) fail('stale', 'base revision differs');
  if (command.branchId !== state.branchId) fail('branch', 'branch differs');
  if (!Object.hasOwn(base.nodes, command.scopeId)) fail('missing-node', command.scopeId);
  const rootId = base.rootId;
  // Copy-on-write: `nodes` is a fresh record whose untouched entries are the base's frozen nodes.
  const nodes: Record<string, PreviewNode> = { ...base.nodes };
  const parents = new Map(meta.index.parents);
  let pieces = meta.index.pieces, hashes = meta.index.hashes, cachesCopied = false;
  const owned = new Set<string>(), removed = new Set<string>(), tombstoned: string[] = [];
  const store = (id: string, node: PreviewNode) => Object.defineProperty(nodes, id, { value: node, enumerable: true, writable: true, configurable: true });
  const own = (id: string): PreviewNode => {
    if (owned.has(id)) return nodes[id];
    const node = nodes[id], copy: PreviewNode = { id: node.id, type: node.type, props: { ...node.props }, children: [...node.children] };
    store(id, copy); owned.add(id); return copy;
  };
  // A cached encoding of a node is valid only while nothing under it changed, so a change drops it and every ancestor's.
  // A cached node implies cached descendants, so the walk can stop at the first node with nothing cached.
  const writable = () => { if (!cachesCopied) { pieces = new Map(pieces); hashes = new Map(hashes); cachesCopied = true; } };
  const invalidate = (id: string) => {
    writable();
    for (let at: string | undefined = id; at !== undefined && pieces.has(at); at = parents.get(at)) { pieces.delete(at); hashes.delete(at); }
  };
  // `scopeId` bounds every operation to its subtree: a node is in scope when walking up from it reaches the scope.
  // A node this command removed was in scope when it was removed, and then reads as missing, not out of scope.
  const inScope = (id: string) => { for (let at: string | undefined = id; at !== undefined; at = parents.get(at)) if (at === command.scopeId) return true; return false; };
  const requireScope = (id: string) => {
    if (!inScope(id) && !removed.has(id)) fail('scope', id);
    if (!Object.hasOwn(nodes, id)) fail('missing-node', id);
  };
  const place = (parentId: string, beforeId: string | null, id: string) => {
    const children = own(parentId).children;
    const index = beforeId === null ? children.length : children.indexOf(beforeId);
    if (index < 0) fail('missing-anchor', String(beforeId));
    children.splice(index, 0, id); parents.set(id, parentId); invalidate(parentId);
  };
  const detach = (id: string) => {
    const parentId = parents.get(id)!, children = own(parentId).children;
    children.splice(children.indexOf(id), 1); parents.delete(id); invalidate(parentId);
  };
  const subtree = (id: string): string[] => {
    const ids: string[] = [], visit = (key: string) => { ids.push(key); nodes[key].children.forEach(visit); };
    visit(id); return ids;
  };
  /** What the whole-document check would object to after an operation, found from the nodes the operation changed. */
  const check = (changed: string[]) => {
    const present = changed.filter(id => Object.hasOwn(nodes, id));
    if (present.length) {
      const probe: Record<string, PreviewNode> = {};
      for (const id of present) Object.defineProperty(probe, id, { value: nodes[id], enumerable: true, writable: true, configurable: true });
      documentSchema.parse({ documentId: base.documentId, revision: base.revision, branchId: base.branchId, rootId, nodes: probe, tombstones: [] });
    }
    const issue = declarationIssue(nodes[rootId], nodes);
    if (issue) fail('screens', issue);
  };
  for (const op of command.operations) {
    const changed: string[] = [];
    if (op.op === 'insert') {
      requireScope(op.parentId);
      if (Object.hasOwn(nodes, op.node.id) || tombstoneSet(base.tombstones).has(op.node.id) || removed.has(op.node.id)) fail('identity', 'ID cannot be reused');
      if (op.node.children.length) fail('ownership', 'insert children with separate operations');
      const fresh = structuredClone(op.node);
      store(op.node.id, fresh); owned.add(op.node.id);
      place(op.parentId, op.beforeId, op.node.id);
      changed.push(op.parentId, op.node.id);
    } else {
      requireScope(op.nodeId);
      if (op.op === 'setType') {
        own(op.nodeId).type = op.type; invalidate(op.nodeId); changed.push(op.nodeId);
      } else if (op.op === 'setProps') {
        const node = own(op.nodeId);
        for (const key of op.unset) delete node.props[key];
        for (const [key, value] of Object.entries(op.set)) Object.defineProperty(node.props, key, { value: structuredClone(value), enumerable: true, configurable: true, writable: true });
        invalidate(op.nodeId); changed.push(op.nodeId);
      } else if (op.op === 'text') {
        if (nodes[op.nodeId].type !== 'text') fail('type', 'text operation requires a text node');
        own(op.nodeId).props.text = op.text; invalidate(op.nodeId); changed.push(op.nodeId);
      } else {
        if (op.nodeId === rootId) fail('root', 'cannot remove or move root');
        if (op.nodeId === command.scopeId) fail('scope', 'placement changes require parent scope');
        const parentId = parents.get(op.nodeId)!;
        if (op.op === 'move') {
          requireScope(op.parentId);
          // The new parent is inside the moved subtree exactly when the moved node is on the new parent's way up to the root.
          for (let at: string | undefined = op.parentId; at !== undefined; at = parents.get(at)) if (at === op.nodeId) fail('cycle', 'cannot move into descendant');
          if (op.beforeId === op.nodeId) fail('missing-anchor', 'self anchor');
          detach(op.nodeId);
          place(op.parentId, op.beforeId, op.nodeId);
          changed.push(parentId, op.parentId);
        } else {
          detach(op.nodeId);
          for (const id of subtree(op.nodeId)) {
            writable(); pieces.delete(id); hashes.delete(id); parents.delete(id);
            delete nodes[id]; owned.delete(id); removed.add(id); tombstoned.push(id);
          }
          changed.push(parentId);
        }
      }
    }
    check(changed);
  }
  const tombstones = tombstoned.length || !meta.sorted ? [...base.tombstones, ...tombstoned].sort() : base.tombstones as string[];
  for (const id of owned) deepFreeze(nodes[id]);
  Object.freeze(nodes); if (tombstones !== base.tombstones) Object.freeze(tombstones);
  const next: DocumentState = { documentId: base.documentId, revision: base.revision, branchId: base.branchId, rootId, nodes, tombstones };
  register(next, { parents, pieces, hashes });
  next.revision = hashJson({ parent: state.revision, command, treeHash: hashScope(next, next.rootId), tombstones: next.tombstones });
  return next;
}
