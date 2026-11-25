import type { RenderNode } from './plan.ts';
// What a render plan node means for its element: classes, styles, attributes and the form/progress/frame state. Shared by the live renderer and the read-only player.
export function applyRenderedProps(e: HTMLElement, rendered: RenderNode, previous: RenderNode | null) {
  const p = rendered.props;
  e.className = p.className;
  for (const key of Object.keys(previous?.props.styles ?? {})) if (!(key in p.styles)) e.style.removeProperty(key);
  for (const [key, value] of Object.entries(p.styles)) e.style.setProperty(key, value);
  for (const key of Object.keys(previous?.props.attributes ?? {})) if (!(key in p.attributes)) e.removeAttribute(key);
  for (const [key, value] of Object.entries(p.attributes)) e.setAttribute(key, value);
  e.id = `canvas-node-${rendered.node.id}`;
  if (['Sheet', 'Popover'].includes(rendered.type)) e.hidden = !p.open;
  if (e instanceof HTMLButtonElement) e.type = 'button';
  if (e instanceof HTMLProgressElement && p.progress) {
    e.max = p.progress.max;
    if (p.progress.value === null) e.removeAttribute('value'); else e.value = p.progress.value;
  }
  if (e instanceof HTMLInputElement && p.input) {
    if (e.type !== p.input.type) e.type = p.input.type;
    e.defaultValue = p.input.defaultValue;
    e.checked = p.input.checked;
  }
  if (e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement || e instanceof HTMLSelectElement || e instanceof HTMLButtonElement) e.disabled = p.disabled;
  if ((e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement) && p.field) {
    e.placeholder = p.field.placeholder;
    e.readOnly = p.field.readOnly;
    e.value = p.field.value;
  }
  if (e instanceof HTMLOptionElement && p.optionValue !== null) e.value = p.optionValue;
  if (e instanceof HTMLDetailsElement) e.open = p.expanded;
  if (e instanceof HTMLIFrameElement && p.managed && e.srcdoc !== p.managed.srcdoc) e.srcdoc = p.managed.srcdoc;
}
