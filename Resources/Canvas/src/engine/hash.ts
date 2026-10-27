import { sha256 } from '@noble/hashes/sha2.js';
import { jsonSchema } from './protocol.ts';
import type { Json, DocumentState } from './protocol.ts';
// FD-C14N-1 avoids host JSON printers: doubles and UTF-16 units have exact bytes.
export function canonical(value: Json): string {
  jsonSchema.parse(value);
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
export function hashJson(value: Json): string {
  return Array.from(sha256(new TextEncoder().encode(canonical(value))), b => b.toString(16).padStart(2, '0')).join('');
}
export function hashScope(state: DocumentState, nodeId: string): string {
  const visit = (id: string, path: Set<string>): Json => {
    const node = state.nodes[id];
    if (!Object.hasOwn(state.nodes, id) || path.has(id)) throw new Error('invalid scope graph');
    return { id: node.id, type: node.type, props: node.props, children: node.children.map(c => visit(c, new Set([...path, id]))) };
  };
  return hashJson(visit(nodeId, new Set()));
}
