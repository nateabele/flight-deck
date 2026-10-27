import { commandSchema, documentSchema } from './protocol.ts';
import type { Command, DocumentState } from './protocol.ts';
import { descendants, fail, validateDocument } from './model.ts';
import { hashJson, hashScope } from './hash.ts';
export function reduce(state: DocumentState, input: Command): DocumentState {
  validateDocument(state);
  const command = commandSchema.parse(input);
  if (command.baseRevision !== state.revision) fail('stale', 'base revision differs');
  if (command.branchId !== state.branchId) fail('branch', 'branch differs');
  const allowed = descendants(state, command.scopeId);
  // Never mutate caller-owned objects, including nested prop values.
  const next = documentSchema.parse(structuredClone(state));
  const requireScope = (id: string) => { if (!allowed.has(id)) fail('scope', id); if (!Object.hasOwn(next.nodes, id)) fail('missing-node', id); };
  const parentOf = (id: string) => Object.values(next.nodes).find(n => n.children.includes(id));
  const place = (parentId: string, beforeId: string | null, id: string) => {
    const children = next.nodes[parentId].children;
    const index = beforeId === null ? children.length : children.indexOf(beforeId);
    if (index < 0) fail('missing-anchor', String(beforeId));
    children.splice(index, 0, id);
  };
  for (const op of command.operations) {
    if (op.op === 'insert') {
      requireScope(op.parentId);
      if (Object.hasOwn(next.nodes, op.node.id) || next.tombstones.includes(op.node.id)) fail('identity', 'ID cannot be reused');
      if (op.node.children.length) fail('ownership', 'insert children with separate operations');
      Object.defineProperty(next.nodes, op.node.id, { value: structuredClone(op.node), enumerable: true, writable: true, configurable: true });
      place(op.parentId, op.beforeId, op.node.id); allowed.add(op.node.id);
    } else {
      requireScope(op.nodeId);
      if (op.op === 'setType') {
        next.nodes[op.nodeId].type = op.type;
      } else if (op.op === 'setProps') {
        for (const key of op.unset) delete next.nodes[op.nodeId].props[key];
        for (const [key, value] of Object.entries(op.set)) Object.defineProperty(next.nodes[op.nodeId].props, key, { value: structuredClone(value), enumerable: true, configurable: true, writable: true });
      } else if (op.op === 'text') {
        if (next.nodes[op.nodeId].type !== 'text') fail('type', 'text operation requires a text node');
        next.nodes[op.nodeId].props.text = op.text;
      } else {
        if (op.nodeId === next.rootId) fail('root', 'cannot remove or move root');
        if (op.nodeId === command.scopeId) fail('scope', 'placement changes require parent scope');
        const parent = parentOf(op.nodeId)!;
        if (op.op === 'move') {
          requireScope(op.parentId);
          if (descendants(next, op.nodeId).has(op.parentId)) fail('cycle', 'cannot move into descendant');
          if (op.beforeId === op.nodeId) fail('missing-anchor', 'self anchor');
          parent.children.splice(parent.children.indexOf(op.nodeId), 1);
          place(op.parentId, op.beforeId, op.nodeId);
        } else {
          parent.children.splice(parent.children.indexOf(op.nodeId), 1);
          for (const id of descendants(next, op.nodeId)) { delete next.nodes[id]; next.tombstones.push(id); }
        }
      }
    }
    validateDocument(next);
  }
  next.tombstones.sort();
  next.revision = hashJson({ parent: state.revision, command, treeHash: hashScope(next, next.rootId), tombstones: next.tombstones });
  return next;
}
