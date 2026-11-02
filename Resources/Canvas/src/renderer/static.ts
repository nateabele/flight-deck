import type { DocumentState } from '../engine/protocol.ts';
import { createRenderPlan } from './plan.ts';
import type { RenderNode, RenderPlan } from './plan.ts';
import type { Viewport } from '../engine/screens.ts';
// Static markup of one screen, for export and for the phone. It is a serialization of the same render plan the DOM
// renderer applies (`DOMRenderer.props`), so the page and the live canvas draw the same tree with the same classes,
// styles and attributes. The page has no script and no network: the policy below refuses both, and the only link
// is the pinned kit stylesheet next to it.
const VOID = new Set(['input', 'hr']);
const escapeText = (value: string) => value.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const escapeAttribute = (value: string) => escapeText(value).replace(/"/g, '&quot;');
const policy = "default-src 'none'; script-src 'none'; style-src 'self' 'unsafe-inline'; img-src data:; font-src 'self'; frame-src about:; form-action 'none'; base-uri 'none'";
export const STATIC_POLICY = policy;
type Attributes = Record<string, string>;
/** What `updateChoice` does to a list, table, radio group or segmented control's rows, decided once for the page. */
function choiceOverrides(plan: RenderPlan): Map<string, { container?: string; attributes: Attributes }> {
  const result = new Map<string, { container?: string; attributes: Attributes }>();
  for (const rendered of plan.nodes.values()) {
    if (!['List', 'Table', 'RadioGroup', 'SegmentedControl'].includes(rendered.type)) continue;
    const children = rendered.node.children.map(id => plan.nodes.get(id)!);
    const checked = children.find(c => c.props.attributes['aria-checked'] === 'true' || c.props.attributes['aria-selected'] === 'true')?.props.attributes['data-kit-option'];
    const value = rendered.props.selection ?? checked ?? '';
    result.set(rendered.node.id, { container: value, attributes: {} });
    const first = children.find(c => c.props.attributes['aria-disabled'] !== 'true');
    const hasSelection = children.some(c => c.props.attributes['data-kit-option'] === value);
    for (const child of children) {
      const attributes: Attributes = {}, selected = child.props.attributes['data-kit-option'] === value, role = child.props.attributes.role;
      if (role === 'radio') {
        attributes['aria-checked'] = String(selected);
        attributes.tabindex = child.props.attributes['aria-disabled'] === 'true' ? '-1' : (selected || (!hasSelection && child === first)) ? '0' : '-1';
      } else if (role === 'option' || child.tag === 'tr') attributes['aria-selected'] = String(selected);
      result.set(child.node.id, { attributes });
    }
  }
  return result;
}
function openTag(rendered: RenderNode, extra: Attributes, choice: ReturnType<typeof choiceOverrides>, parentSelection: string | null): string {
  const p = rendered.props, attributes: Attributes = { ...p.attributes, ...(choice.get(rendered.node.id)?.attributes ?? {}), ...extra };
  const styles = { ...p.styles };
  const flags: string[] = [];
  const container = choice.get(rendered.node.id)?.container;
  if (container !== undefined) attributes['data-kit-value'] = container;
  if (['Sheet', 'Popover'].includes(rendered.type) && !p.open) flags.push('hidden');
  if (rendered.tag === 'button') attributes.type = 'button';
  if (rendered.tag === 'progress' && p.progress) { attributes.max = String(p.progress.max); if (p.progress.value !== null) attributes.value = String(p.progress.value); }
  if (rendered.tag === 'input' && p.input) {
    if (p.input.type !== 'text') attributes.type = p.input.type; // the live renderer leaves the default type unset too
    if (p.field) attributes.value = p.field.value; else if (p.input.defaultValue) attributes.value = p.input.defaultValue;
    if (p.input.checked) flags.push('checked');
    if (p.input.type === 'range') {
      const min = Number(attributes.min ?? 0), max = Number(attributes.max ?? 1), ratio = (Number(attributes.value) - min) / (max - min);
      styles['--kit-slider-ratio'] = String(Number.isFinite(ratio) ? Math.min(1, Math.max(0, ratio)) : 0);
    }
  }
  if (['input', 'textarea'].includes(rendered.tag) && p.field) {
    if (p.field.placeholder) attributes.placeholder = p.field.placeholder;
    if (p.field.readOnly) flags.push('readonly');
  }
  if (['input', 'textarea', 'select', 'button'].includes(rendered.tag) && p.disabled) flags.push('disabled');
  if (rendered.tag === 'option') { if (p.optionValue !== null) attributes.value = p.optionValue; if (parentSelection !== null && p.optionValue === parentSelection) flags.push('selected'); }
  if (rendered.tag === 'details' && p.expanded) flags.push('open');
  if (rendered.tag === 'iframe' && p.managed) attributes.srcdoc = p.managed.srcdoc;
  const all: Attributes = { class: p.className, ...attributes, id: `canvas-node-${rendered.node.id}`, 'data-node-id': rendered.node.id };
  const style = Object.entries(styles).map(([key, value]) => `${key}:${value}`).join(';');
  const parts = [rendered.tag, ...Object.entries(all).map(([key, value]) => `${key}="${escapeAttribute(value)}"`), ...(style ? [`style="${escapeAttribute(style)}"`] : []), ...flags];
  return `<${parts.join(' ')}>`;
}
function serialize(plan: RenderPlan, id: string, path: ReadonlySet<string> | null, choice: ReturnType<typeof choiceOverrides>, parentSelection: string | null): string {
  const rendered = plan.nodes.get(id)!;
  // Ancestors of the screen keep their own box (so inherited layout and appearance apply) but carry only the screen.
  const children = rendered.node.children.filter(child => path === null || path.has(child));
  const selection = rendered.tag === 'select' ? rendered.props.selection : null;
  const open = openTag(rendered, {}, choice, parentSelection);
  if (VOID.has(rendered.tag)) return open;
  const inner = rendered.tag === 'textarea' && rendered.props.field ? escapeText(rendered.props.field.value)
    : children.map(child => serialize(plan, child, path, choice, selection)).join('') + (rendered.props.text !== null ? escapeText(rendered.props.text) : '');
  return `${open}${inner}</${rendered.tag}>`;
}
export type StaticPage = { screenId: string; viewport: { id: string; width: number; height: number }; title: string; stylesheet: string };
/** One screen (a node of `state`) at one viewport as a complete, script-less page. The screen's ancestors are kept; its siblings are not. */
export function renderStaticPage(state: DocumentState, page: StaticPage, plan: RenderPlan = createRenderPlan(state)): string {
  const rootId = plan.state.rootId, path = new Set<string>();
  if (page.screenId === rootId) { for (const id of plan.nodes.keys()) path.add(id); }
  else {
    const parents = new Map<string, string>();
    for (const node of Object.values(plan.state.nodes)) for (const child of node.children) parents.set(child, node.id);
    if (!parents.has(page.screenId)) throw new Error(`unknown_screen: ${page.screenId}`);
    // The node itself and its whole subtree are drawn; above it only the chain of ancestors.
    const stack = [page.screenId];
    for (let next = stack.pop(); next !== undefined; next = stack.pop()) { path.add(next); stack.push(...plan.state.nodes[next].children); }
    for (let up = parents.get(page.screenId); up !== undefined; up = parents.get(up)) path.add(up);
  }
  const body = serialize(plan, rootId, page.screenId === rootId ? null : path, choiceOverrides(plan), null);
  const { width, height } = page.viewport;
  return `<!doctype html>\n<html lang="en"><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${escapeAttribute(policy)}">`
    + `<meta name="viewport" content="width=${width}, initial-scale=1"><title>${escapeText(page.title)}</title><link rel="stylesheet" href="${escapeAttribute(page.stylesheet)}">`
    + `<style>html,body{margin:0}body{width:${width}px;min-height:${height}px;overflow-x:hidden}</style></head>`
    + `<body data-fd-screen="${escapeAttribute(page.screenId)}" data-fd-viewport="${escapeAttribute(page.viewport.id)}">${body}</body></html>\n`;
}
export type { Viewport };
