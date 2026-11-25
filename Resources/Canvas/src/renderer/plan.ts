import type { DocumentState, PreviewNode } from '../engine/protocol.ts';
import { validateDocument } from '../engine/model.ts';
import { controlIdentity } from './state.ts';
import { canonicalType, validateKitNode } from '../kit/catalog.ts';
import { defaultEnvironment, environment } from '../kit/layout.ts';
import type { Environment } from '../kit/layout.ts';
import { prepareControl } from '../kit/controls.ts';
import { DECLARATION_KEYS } from '../engine/screens.ts';
import { flowsOf, navigateIssue } from './flow.ts';
export type RenderNode = { node: PreviewNode; type: string; tag: string; identity: string; resetFingerprint: string[]; props: ReturnType<typeof prepareControl>; };
export type RenderPlan = { state: DocumentState; nodes: Map<string, RenderNode>; };
export function createRenderPlan(input: DocumentState): RenderPlan {
  // No live DOM work, even conversions, happens before every node passes this boundary.
  const state = structuredClone(input); validateDocument(state);
  const nodes = new Map<string, RenderNode>();
  const visit = (id: string, parentType: string | null, parentEnv: Environment) => {
    const node = state.nodes[id], type = canonicalType(node.type);
    // The root's screen/viewport declaration is document metadata the engine validates, not a kit prop.
    const recipe = validateKitNode(parentType === null ? { ...node, props: Object.fromEntries(Object.entries(node.props).filter(([key]) => !(DECLARATION_KEYS as readonly string[]).includes(key))) } : node);
    if (recipe.parent && parentType !== null && !recipe.parent.includes(parentType)) throw new Error(`invalid_parent: ${id}`);
    if (recipe.children && node.children.some(child => !recipe.children!.includes(canonicalType(state.nodes[child].type)))) throw new Error(`invalid_children: ${id}`);
    const env = environment(node, parentEnv);
    nodes.set(id, { node, type, tag: recipe.tag, identity: controlIdentity({ ...node, type }), resetFingerprint: ['valueReset', 'value', 'checked', 'selected', 'open', 'expanded'].map(k => JSON.stringify(node.props[k] ?? null)), props: prepareControl(node, type, env) });
    if (type === 'TableRow' && node.children.every(child => canonicalType(state.nodes[child].type) === 'TableHeader')) {
      for (const attr of ['data-kit-option', 'tabindex', 'aria-selected']) delete nodes.get(id)!.props.attributes[attr];
    }
    if (parentType === null && node.props.appearance === undefined) nodes.get(id)!.props.attributes['data-kit-appearance'] = 'system';
    for (const child of node.children) visit(child, type, env);
  };
  visit(state.rootId, null, defaultEnvironment);
  // A flow link is a reference to a screen of this document, refused here with the other structural errors, before anything is drawn.
  for (const { from, to } of flowsOf(state)) { const issue = navigateIssue(state, to); if (issue) throw new Error(`invalid_navigate: ${from} -> ${to}; ${issue}`); }
  return { state, nodes };
}
