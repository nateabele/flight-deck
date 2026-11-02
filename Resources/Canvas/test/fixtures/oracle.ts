// The engine's reduce, validation and tree hash exactly as they were before the performance round (git 7a185d69),
// kept only here so the property tests can prove the optimized engine produces byte-identical hashes and the same
// refusals. Nothing in src/ imports this file. Do not "improve" it: its slowness is the point.
import { commandSchema, documentSchema } from '../../src/engine/protocol.ts';
import type { Command, DocumentState, Json } from '../../src/engine/protocol.ts';
import { CanvasError, fail } from '../../src/engine/model.ts';
import { hashJson } from '../../src/engine/hash.ts';
import { declarationIssue } from '../../src/engine/screens.ts';
export { CanvasError };
export function oracleDescendants(state: DocumentState, id: string): Set<string> {
  const result = new Set<string>();
  const visit = (key: string) => {
    if (result.has(key)) fail('cycle', 'node visited twice');
    const node = state.nodes[key];
    if (!Object.hasOwn(state.nodes, key)) fail('missing-node', key);
    result.add(key); node.children.forEach(visit);
  };
  visit(id); return result;
}
export function oracleValidate(state: DocumentState): void {
  documentSchema.parse(state);
  const seen = oracleDescendants(state, state.rootId);
  if (seen.size !== Object.keys(state.nodes).length) fail('ownership', 'all nodes must belong to the root');
  if (new Set(state.tombstones).size !== state.tombstones.length) fail('identity', 'duplicate tombstones');
  for (const [id, node] of Object.entries(state.nodes)) {
    if (id !== node.id || state.tombstones.includes(id)) fail('identity', 'node key mismatch or reused tombstone');
  }
  const issue = declarationIssue(state.nodes[state.rootId], state.nodes);
  if (issue) fail('screens', issue);
}
export function oracleHashScope(state: DocumentState, nodeId: string): string {
  const visit = (id: string, path: Set<string>): Json => {
    const node = state.nodes[id];
    if (!Object.hasOwn(state.nodes, id) || path.has(id)) throw new Error('invalid scope graph');
    return { id: node.id, type: node.type, props: node.props, children: node.children.map(c => visit(c, new Set([...path, id]))) };
  };
  return hashJson(visit(nodeId, new Set()));
}
export function oracleReduce(state: DocumentState, input: Command): DocumentState {
  oracleValidate(state);
  const command = commandSchema.parse(input);
  if (command.baseRevision !== state.revision) fail('stale', 'base revision differs');
  if (command.branchId !== state.branchId) fail('branch', 'branch differs');
  const allowed = oracleDescendants(state, command.scopeId);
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
          if (oracleDescendants(next, op.nodeId).has(op.parentId)) fail('cycle', 'cannot move into descendant');
          if (op.beforeId === op.nodeId) fail('missing-anchor', 'self anchor');
          parent.children.splice(parent.children.indexOf(op.nodeId), 1);
          place(op.parentId, op.beforeId, op.nodeId);
        } else {
          parent.children.splice(parent.children.indexOf(op.nodeId), 1);
          for (const id of oracleDescendants(next, op.nodeId)) { delete next.nodes[id]; next.tombstones.push(id); }
        }
      }
    }
    oracleValidate(next);
  }
  next.tombstones.sort();
  next.revision = hashJson({ parent: state.revision, command, treeHash: oracleHashScope(next, next.rootId), tombstones: next.tombstones });
  return next;
}
/** `canonical` exactly as it was before the performance round (no string memo, no hex tables): the oracle for the faster encoder. */
export function oracleCanonical(value: Json): string {
  const encode = (v: Json): string => {
    if (v === null) return 'n';
    if (typeof v === 'boolean') return v ? 't' : 'f';
    if (typeof v === 'number') {
      const bytes = new DataView(new ArrayBuffer(8));
      bytes.setFloat64(0, Object.is(v, -0) ? 0 : v, false);
      return 'd' + Array.from(new Uint8Array(bytes.buffer), b => b.toString(16).padStart(2, '0')).join('');
    }
    if (typeof v === 'string') {
      let units = '';
      for (let i = 0; i < v.length; i++) units += v.charCodeAt(i).toString(16).padStart(4, '0');
      return `s${v.length}:${units}`;
    }
    if (Array.isArray(v)) return `a${v.length}:` + v.map(encode).join('');
    const keys = Object.keys(v).sort();
    return `o${keys.length}:` + keys.map(k => encode(k) + encode(v[k])).join('');
  };
  return encode(value);
}
