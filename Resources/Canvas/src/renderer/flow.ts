import type { DocumentState } from '../engine/protocol.ts';
import { declarationOf } from '../engine/screens.ts';
// The screens of a document and the flow links between them (`navigate`), as the static pages, the exported player and the live canvas's
// Play mode all read them. A document that declares no screens has one: the document itself.
export type FlowScreen = { id: string; title: string };
export type Flow = { from: string; to: string };
export const IMPLICIT_SCREEN_TITLE = 'Document';
export function screensOf(state: DocumentState): FlowScreen[] {
  const declared = declarationOf(state.nodes[state.rootId], state.nodes);
  return declared.screens.length ? declared.screens.map(s => ({ id: s.id, title: s.label })) : [{ id: state.rootId, title: IMPLICIT_SCREEN_TITLE }];
}
export function entryScreenOf(state: DocumentState): string {
  return declarationOf(state.nodes[state.rootId], state.nodes).defaultScreen ?? state.rootId;
}
/** Every `navigate` link, in document order. */
export function flowsOf(state: DocumentState): Flow[] {
  const flows: Flow[] = [], stack = [state.rootId];
  for (let id = stack.pop(); id !== undefined; id = stack.pop()) {
    const node = state.nodes[id];
    if (typeof node.props.navigate === 'string') flows.push({ from: id, to: node.props.navigate });
    for (let i = node.children.length - 1; i >= 0; i--) stack.push(node.children[i]);
  }
  return flows;
}
/** Why `to` cannot be a flow target, or null: it must be one of the document's screens. */
export function navigateIssue(state: DocumentState, to: string): string | null {
  return screensOf(state).some(s => s.id === to) ? null : `${to} is not a screen of this document`;
}
/**
 * The nodes drawn for one screen: the screen's whole subtree and, above it, only the chain of its ancestors (so inherited layout and
 * appearance apply). `null` means the whole document (the screen is the root). Not a screen of the tree is `unknown_screen`.
 */
export function screenPath(state: DocumentState, screenId: string): Set<string> | null {
  if (screenId === state.rootId) return null;
  const parents = new Map<string, string>();
  for (const node of Object.values(state.nodes)) for (const child of node.children) parents.set(child, node.id);
  if (!parents.has(screenId)) throw new Error(`unknown_screen: ${screenId}`);
  const path = new Set<string>(), stack = [screenId];
  for (let next = stack.pop(); next !== undefined; next = stack.pop()) { path.add(next); stack.push(...state.nodes[next].children); }
  for (let up = parents.get(screenId); up !== undefined; up = parents.get(up)) path.add(up);
  return path;
}
