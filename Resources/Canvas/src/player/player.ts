import { createRenderPlan } from '../renderer/plan.ts';
import type { RenderNode } from '../renderer/plan.ts';
import { applyRenderedProps } from '../renderer/apply-props.ts';
import { screenPath } from '../renderer/flow.ts';
import { attachBindings } from '../kit/bindings.ts';
import { compatibleValue } from '../kit/constraints.ts';
import { updateChoice, updateSliderPaint } from '../kit/state.ts';
import { restore } from '../renderer/state.ts';
import { PLAYER_DATA_ID } from './document.ts';
import type { PlayerDocument } from './document.ts';
import { resolveLocation } from './location.ts';
// The exported player: a read-only DOM draw of one checkpoint. It has no engine, journal, storage or network. The comp's data is
// embedded in the page. Controls work on the page only (nothing is persisted or posted, and a reload resets them); activating a control
// that names a screen (`data-kit-navigate`) sets `location.hash`, and the hash is the only thing that selects what is shown.
const doc = JSON.parse(document.getElementById(PLAYER_DATA_ID)!.textContent!) as PlayerDocument;
const plan = createRenderPlan(doc.document);
const elements = new Map<string, HTMLElement>();
const inert = () => { };
function build(id: string): HTMLElement {
  const rendered: RenderNode = plan.nodes.get(id)!, e = document.createElement(rendered.tag);
  e.dataset.nodeId = id;
  applyRenderedProps(e, rendered, null);
  for (const child of rendered.node.children) e.append(build(child));
  if (rendered.props.text !== null) e.append(document.createTextNode(rendered.props.text));
  if (e instanceof HTMLSelectElement && rendered.props.selection !== null) e.value = rendered.props.selection;
  if (['List', 'Table', 'RadioGroup', 'SegmentedControl'].includes(rendered.type)) {
    updateChoice(e, rendered.props.selection ?? [...e.children].find(c => c.getAttribute('aria-checked') === 'true' || c.getAttribute('aria-selected') === 'true')?.getAttribute('data-kit-option') ?? '');
  }
  attachBindings(e, () => rendered.node, inert, inert);
  elements.set(id, e);
  return e;
}
/** The values the checkpoint captured seed the live controls; one that no longer fits its control is simply not applied. */
function seed(snapshot: NonNullable<PlayerDocument['interaction']>) {
  for (const control of snapshot.controls) {
    const e = elements.get(control.nodeId), rendered = plan.nodes.get(control.nodeId);
    if (!e || !rendered || rendered.identity !== control.identity) continue;
    const value = control.value;
    if (typeof value === 'string' && (!compatibleValue(value, rendered.props.constraints) || (e instanceof HTMLSelectElement && ![...e.options].some(o => o.value === value)))) continue;
    restore(e, { identity: rendered.identity, dirty: true, composing: false, reset: undefined, scrollTop: 0, scrollLeft: 0, ...(typeof value === 'boolean' ? { checked: value } : { value }) });
    updateSliderPaint(e);
  }
}
const root = document.getElementById('fd-player')!;
root.append(build(plan.state.rootId));
for (const e of elements.values()) updateSliderPaint(e);
if (doc.interaction) seed(doc.interaction);
const viewportMeta = document.querySelector<HTMLMetaElement>('meta[name="viewport"]');
function show() {
  const where = resolveLocation(doc, location.hash, location.search);
  const path = screenPath(plan.state, where.screen), viewport = doc.viewports.find(v => v.id === where.viewport)!;
  for (const [id, e] of elements) e.toggleAttribute('data-fd-off', path !== null && !path.has(id));
  document.body.style.width = `${viewport.width}px`; document.body.style.minHeight = `${viewport.height}px`; document.body.style.overflowX = 'hidden';
  viewportMeta?.setAttribute('content', `width=${viewport.width}, initial-scale=1`);
  document.body.dataset.fdScreen = where.screen; document.body.dataset.fdViewport = where.viewport;
  document.title = `${doc.screens.find(s => s.id === where.screen)!.title} (${viewport.id})`;
}
document.addEventListener('click', event => {
  const link = event.target instanceof Element ? event.target.closest('[data-kit-navigate]') : null;
  if (!link || link.getAttribute('aria-disabled') === 'true') return;
  const to = link.getAttribute('data-kit-navigate')!;
  if (!doc.screens.some(s => s.id === to)) return;
  const hash = `#${encodeURIComponent(to)}`;
  if (location.hash === hash) show(); else location.hash = hash;
  window.scrollTo(0, 0);
});
window.addEventListener('hashchange', show);
show();
