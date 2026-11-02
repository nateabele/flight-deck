import { createDocument } from '../../src/engine/model.ts';
import type { DocumentState } from '../../src/engine/protocol.ts';
/** A page of `groups` stacks with `n / groups - 1` text leaves each: n + 1 nodes, depth 3. */
export function bigDocument(n: number, groups = 20): DocumentState {
  const s = createDocument('document-a');
  const nodes: DocumentState['nodes'] = { page: { id: 'page', type: 'VStack', props: {}, children: [] } };
  for (let g = 0; g < groups; g++) {
    const gid = `g${g}`; nodes[gid] = { id: gid, type: 'VStack', props: { gap: 4 }, children: [] }; nodes.page.children.push(gid);
    for (let i = 0; i < n / groups - 1; i++) { const id = `n${g}_${i}`; nodes[id] = { id, type: 'text', props: { text: `Item ${g}.${i}` }, children: [] }; nodes[gid].children.push(id); }
  }
  return { ...s, rootId: 'page', nodes };
}
