import type { PreviewNode } from '../engine/protocol.ts';
import { updateChoice } from '../kit/state.ts';
export type Reset = { nodeId: string; reason: string; };
export function controlIdentity(node: PreviewNode): string {
  return JSON.stringify([node.type, node.props.inputType ?? '', node.props.bindingId ?? null, node.props.serializerVersion ?? 1, node.props.captureValue ?? false]);
}
export type LocalState = {
  identity: string; dirty: boolean; composing: boolean; reset: unknown;
  value?: string; checked?: boolean; start?: number | null; end?: number | null; direction?: 'forward' | 'backward' | 'none' | null;
  open?: boolean; hidden?: boolean; choice?: string; scrollTop: number; scrollLeft: number;
};
export function capture(element: HTMLElement, previous: LocalState): LocalState {
  const result = { ...previous, scrollTop: element.scrollTop, scrollLeft: element.scrollLeft };
  if (element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement) {
    result.value = element.value;
    if (element instanceof HTMLInputElement) result.checked = element.checked;
    result.start = element.selectionStart; result.end = element.selectionEnd; result.direction = element.selectionDirection;
  }
  if (element instanceof HTMLSelectElement) result.value = element.value;
  if (element.dataset.kitValue !== undefined) result.choice = element.dataset.kitValue;
  if (['Sheet', 'Popover'].includes(element.dataset.kitType ?? '')) result.hidden = element.hidden;
  if (element instanceof HTMLDetailsElement) result.open = element.open;
  return result;
}
export function restore(element: HTMLElement, state: LocalState) {
  if (element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement || element instanceof HTMLSelectElement) {
    if (state.value !== undefined && element.value !== state.value) element.value = state.value;
    if (element instanceof HTMLInputElement && state.checked !== undefined) element.checked = state.checked;
    if (!(element instanceof HTMLSelectElement) && state.start != null && state.end != null) {
      try { element.setSelectionRange(state.start, state.end, state.direction ?? undefined); } catch { /* Non-text input types have no caret. */ }
    }
  }
  if (element instanceof HTMLDetailsElement && state.open !== undefined) element.open = state.open;
  if (state.choice !== undefined) updateChoice(element, state.choice);
  if (state.hidden !== undefined) element.hidden = state.hidden;
  element.scrollTop = state.scrollTop; element.scrollLeft = state.scrollLeft;
}

type Point = { element: HTMLElement; node: Node; offset: number; text: string | null; };
export function captureSelection(container: HTMLElement): (() => void) | undefined {
  const selection = container.ownerDocument.getSelection();
  const active = container.ownerDocument.activeElement;
  if (active instanceof HTMLInputElement || active instanceof HTMLTextAreaElement) return;
  if (!selection?.anchorNode || !selection.focusNode || !container.contains(selection.anchorNode) || !container.contains(selection.focusNode)) return;
  const point = (node: Node, offset: number): Point => ({ element: (node instanceof HTMLElement ? node : node.parentElement)!, node, offset, text: node.textContent });
  const anchor = point(selection.anchorNode, selection.anchorOffset), focus = point(selection.focusNode, selection.focusOffset);
  return () => {
    if ([anchor, focus].every(p => container.contains(p.node) && p.node.textContent === p.text)) {
      try { selection.setBaseAndExtent(anchor.node, anchor.offset, focus.node, focus.offset); } catch { /* Changed text explicitly invalidates that selection. */ }
    }
  };
}
