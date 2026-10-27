import type { PreviewNode } from '../engine/protocol.ts';
import { interaction, updateChoice, updateSliderPaint } from './state.ts';
import type { Interaction } from './state.ts';
export function attachBindings(element: HTMLElement, current: () => PreviewNode, emit: (event: Interaction) => void, dirty: () => void) {
  const notify = (kind: string) => { const node = current(); if (node.props.action || node.props.bindingId) emit(interaction(node, element, kind)); };
  const disabled = () => element.getAttribute('aria-disabled') === 'true';
  for (const kind of ['input', 'change']) element.addEventListener(kind, event => { if (event.target !== element || disabled()) return; dirty(); updateSliderPaint(element); notify(kind); });
  element.addEventListener('click', event => {
    if (disabled()) return;
    const target = event.target instanceof Element ? event.target.closest<HTMLElement>('[data-kit-option]') : null;
    if (target && target.parentElement === element && target.getAttribute('aria-disabled') !== 'true') { updateChoice(element, target.dataset.kitOption!); dirty(); notify('selection'); }
    else if (element.tagName === 'BUTTON' && event.target instanceof Node && element.contains(event.target)) notify('activate');
  });
  element.addEventListener('keydown', event => {
    if (disabled() || event.defaultPrevented) return;
    const type = element.dataset.kitType;
    if (['Sheet', 'Popover'].includes(type!) && event.key === 'Escape' && current().props.dismissible !== false) { element.hidden = true; dirty(); notify('dismiss'); event.preventDefault(); }
    const choices = [...element.children].filter(e => e.hasAttribute('data-kit-option') && e.getAttribute('aria-disabled') !== 'true') as HTMLElement[];
    if (!choices.length) return;
    const active = element.ownerDocument.activeElement;
    const index = choices.indexOf(active as HTMLElement);
    // Editing controls and nested groups own their bubbled keys. Only a focused direct
    // choice may drive this group's roving focus/selection.
    if (index < 0 || event.target !== active) return;
    let next: number | undefined;
    if (['ArrowRight', 'ArrowDown'].includes(event.key)) next = (index + 1) % choices.length;
    if (['ArrowLeft', 'ArrowUp'].includes(event.key)) next = (index - 1 + choices.length) % choices.length;
    if (event.key === 'Home') next = 0; if (event.key === 'End') next = choices.length - 1;
    if (next !== undefined) { event.preventDefault(); const target = choices[next]; target.focus(); updateChoice(element, target.dataset.kitOption!); dirty(); notify('selection'); }
    if ([' ', 'Enter'].includes(event.key) && index >= 0 && choices[index].tagName !== 'BUTTON') { event.preventDefault(); choices[index].click(); }
  });
}
