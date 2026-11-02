import { createDocument } from '../../src/engine/model.ts';
import type { DocumentState, Command, Json } from '../../src/engine/protocol.ts';
export function pageFixture(): DocumentState {
  const state = createDocument('document-a');
  return { ...state, rootId: 'page', nodes: {
    page: { id: 'page', type: 'VStack', props: {}, children: ['sidebar', 'main'] },
    sidebar: { id: 'sidebar', type: 'VStack', props: { width: 160 }, children: ['search'] },
    search: { id: 'search', type: 'TextField', props: {}, children: [] },
    main: { id: 'main', type: 'text', props: { text: 'Main' }, children: [] },
  }};
}
export function setPropsCommand(state: DocumentState, nodeId: string, set: Record<string, Json>): Command {
  return { eventId: 'event-a', actorId: 'actor-a', scopeId: nodeId, branchId: state.branchId,
    baseRevision: state.revision, transactionId: 'transaction-a',
    operations: [{ op: 'setProps', nodeId, set, unset: [] }] };
}
