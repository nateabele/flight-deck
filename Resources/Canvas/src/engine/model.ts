import { documentSchema } from './protocol.ts';
import type { DocumentState } from './protocol.ts';
import { hashJson } from './hash.ts';
import { declarationIssue } from './screens.ts';
export class CanvasError extends Error {
  code: string;
  constructor(code: string, message: string) { super(message); this.code = code; }
}
export function fail(code: string, message: string): never { throw new CanvasError(code, message); }
export function createDocument(id: string): DocumentState {
  const rootId = 'root';
  return documentSchema.parse({ documentId: id, revision: hashJson({ documentId: id, genesis: 1 }), branchId: 'main', rootId, nodes: { root: { id: rootId, type: 'document', props: {}, children: [] } }, tombstones: [] });
}
export function descendants(state: DocumentState, id: string): Set<string> {
  const result = new Set<string>();
  const visit = (key: string) => {
    if (result.has(key)) fail('cycle', 'node visited twice');
    const node = state.nodes[key];
    if (!Object.hasOwn(state.nodes, key)) fail('missing-node', key);
    result.add(key); node.children.forEach(visit);
  };
  visit(id); return result;
}
export function validateDocument(state: DocumentState): void {
  documentSchema.parse(state);
  const seen = descendants(state, state.rootId);
  if (seen.size !== Object.keys(state.nodes).length) fail('ownership', 'all nodes must belong to the root');
  if (new Set(state.tombstones).size !== state.tombstones.length) fail('identity', 'duplicate tombstones');
  for (const [id, node] of Object.entries(state.nodes)) {
    if (id !== node.id || state.tombstones.includes(id)) fail('identity', 'node key mismatch or reused tombstone');
  }
  const issue = declarationIssue(state.nodes[state.rootId], state.nodes);
  if (issue) fail('screens', issue);
}
