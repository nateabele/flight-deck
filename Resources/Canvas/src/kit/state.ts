import type { PreviewNode } from '../engine/protocol.ts';
import { canonicalType } from './catalog.ts';
export type Interaction = { nodeId: string; action?: string; bindingId?: string; serializerVersion: number; kind: string; value?: string | number | boolean; };
export function interaction(node: PreviewNode, element: HTMLElement, kind: string): Interaction {
  const p = node.props;
  const result: Interaction = { nodeId: node.id, kind, serializerVersion: Number(p.serializerVersion ?? 1), ...(p.action ? { action: String(p.action) } : {}), ...(p.bindingId ? { bindingId: String(p.bindingId) } : {}) };
  // Private values remain local. Even explicit capture cannot export secure-field values.
  if (p.captureValue === true && canonicalType(node.type) !== 'SecureField' && !(element instanceof HTMLInputElement && element.type === 'password')) {
    if (element instanceof HTMLInputElement) result.value = ['checkbox', 'radio'].includes(element.type) ? element.checked : ['range', 'number'].includes(element.type) ? element.valueAsNumber : element.value;
    else if (element instanceof HTMLTextAreaElement || element instanceof HTMLSelectElement) result.value = element.value;
    else if (element.dataset.kitValue !== undefined) result.value = element.dataset.kitValue;
  }
  return result;
}
export function updateChoice(element: HTMLElement, value: string) {
  element.dataset.kitValue = value;
  const children = [...element.children] as HTMLElement[];
  const first = children.find(c => c.getAttribute('aria-disabled') !== 'true');
  const hasSelection = children.some(c => c.dataset.kitOption === value);
  for (const child of children) {
    const role = child.getAttribute('role'), selected = child.dataset.kitOption === value;
    if (role === 'radio') { child.setAttribute('aria-checked', String(selected)); child.tabIndex = child.getAttribute('aria-disabled') === 'true' ? -1 : (selected || (!hasSelection && child === first)) ? 0 : -1; }
    else if (role === 'option' || child.tagName === 'TR') child.setAttribute('aria-selected', String(selected));
  }
}
