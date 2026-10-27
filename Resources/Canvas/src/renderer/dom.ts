import type { DocumentState } from '../engine/protocol.ts';
import { capture, restore, captureSelection } from './state.ts';
import type { LocalState, Reset } from './state.ts';
import { createRenderPlan } from './plan.ts';
import type { RenderNode } from './plan.ts';
import { attachBindings } from '../kit/bindings.ts';
import { compatibleValue } from '../kit/constraints.ts';
import { updateChoice, updateSliderPaint } from '../kit/state.ts';
import type { Interaction } from '../kit/state.ts';

type Entry = { element: HTMLElement; state: LocalState; rendered: RenderNode; };
export class DOMRenderer {
  private entries = new Map<string, Entry>();
  private pending?: DocumentState;
  readonly resets: Reset[] = [];
  onInteraction?: (event: Interaction) => void;
  constructor(readonly container: HTMLElement) { }
  validate(state: DocumentState) { createRenderPlan(state); }

  apply(input: DocumentState): { deferred: boolean; resets: Reset[]; } {
    const plan = createRenderPlan(input);
    // Preflight must finish even when composition defers the patch. An invalid command
    // must not replace a valid pending patch or clear last-good reset/dirty records.
    this.resets.length = 0;
    if ([...this.entries.values()].some(e => e.state.composing)) {
      this.pending = plan.state;
      return { deferred: true, resets: [] };
    }
    const restoreSelection = captureSelection(this.container);
    const active = this.container.ownerDocument.activeElement as HTMLElement | null;
    const states = new Map([...this.entries].map(([id, e]) => [id, capture(e.element, e.state)]));
    const next = new Map<string, Entry>();
    const visit = (id: string): HTMLElement => {
      const rendered = plan.nodes.get(id)!;
      const { node, identity } = rendered;
      const old = this.entries.get(id), saved = states.get(id);
      const compatible = old && saved?.identity === identity;
      const explicitReset = old && rendered.resetFingerprint.some((value, index) => value !== old.rendered.resetFingerprint[index]);
      const entry = compatible ? old : this.create(rendered);
      if (old && !compatible) this.resets.push({ nodeId: id, reason: 'control/binding/serializer changed' });
      if (explicitReset) this.resets.push({ nodeId: id, reason: 'explicit reset' });
      const e = entry.element;
      this.props(e, rendered, entry.rendered);
      const desired: Node[] = node.children.map(visit);
      if (rendered.props.text !== null) {
        const text = e.firstChild?.nodeType === Node.TEXT_NODE
          ? e.firstChild as Text : this.container.ownerDocument.createTextNode('');
        if (text.data !== rendered.props.text) text.data = rendered.props.text;
        desired.push(text);
      }
      // Owned text and keyed elements share one order. Ignoring text nodes leaves stale
      // leaf labels behind; replacing the whole container would blur surviving controls.
      desired.forEach((child, index) => {
        if (e.childNodes[index] !== child) e.insertBefore(child, e.childNodes[index] ?? null);
      });
      const owned = new Set(desired);
      for (const child of [...e.childNodes]) if (!owned.has(child)) child.remove();
      // A selection cannot take effect until its Option children (including new ones)
      // exist. Apply it before compatible dirty restoration so explicit resets win.
      if (e instanceof HTMLSelectElement && rendered.props.selection !== null) e.value = rendered.props.selection;
      if (['List', 'Table', 'RadioGroup', 'SegmentedControl'].includes(rendered.type)) {
        const value = rendered.props.selection ?? [...e.children].find(c => c.getAttribute('aria-checked') === 'true' || c.getAttribute('aria-selected') === 'true')?.getAttribute('data-kit-option') ?? '';
        updateChoice(e, value);
      }
      let preserve = compatible && saved && !explicitReset;
      if (preserve && saved && saved.dirty && saved.value !== undefined && old && JSON.stringify(rendered.props.constraints) !== JSON.stringify(old.rendered.props.constraints) && !compatibleValue(saved.value, rendered.props.constraints)) {
        preserve = false;
        this.resets.push({ nodeId: id, reason: 'constraints changed: incompatible dirty value' });
      }
      if (preserve && saved?.choice && ![...e.children].some(c => (c as HTMLElement).dataset.kitOption === saved.choice)) {
        preserve = false;
        this.resets.push({ nodeId: id, reason: 'selected option removed' });
      }
      if (preserve && saved && e instanceof HTMLSelectElement && saved.value !== undefined && ![...e.options].some(o => o.value === saved.value)) {
        preserve = false;
        this.resets.push({ nodeId: id, reason: 'selected option removed' });
      }
      if (preserve && saved) {
        restore(e, { ...saved, value: saved.dirty ? saved.value : undefined, checked: saved.dirty ? saved.checked : undefined, choice: saved.dirty ? saved.choice : undefined });
        entry.state = saved;
      } else {
        entry.state = { identity, dirty: false, composing: false, reset: node.props.valueReset, scrollTop: 0, scrollLeft: 0 };
      }
      entry.rendered = rendered;
      next.set(id, entry);
      return e;
    };
    const root = visit(plan.state.rootId);
    if (this.container.firstElementChild !== root) this.container.replaceChildren(root);
    for (const [id, old] of this.entries) {
      if (!next.has(id)) { old.element.remove(); this.resets.push({ nodeId: id, reason: 'removed' }); }
    }
    this.entries = next;
    if (active && this.container.contains(active) && active.ownerDocument.activeElement !== active) active.focus({ preventScroll: true });
    // Restore after the complete subtree moves/layout; hidden views need no rAF.
    for (const entry of next.values()) {
      const saved = states.get(entry.rendered.node.id);
      if (saved && saved.identity === entry.state.identity && !this.resets.some(r => r.nodeId === entry.rendered.node.id)) {
        restore(entry.element, { ...saved, value: saved.dirty ? saved.value : undefined, checked: saved.dirty ? saved.checked : undefined, choice: saved.dirty ? saved.choice : undefined });
      }
    }
    for (const entry of next.values()) updateSliderPaint(entry.element);
    restoreSelection?.();
    return { deferred: false, resets: [...this.resets] };
  }

  private create(rendered: RenderNode): Entry {
    const element = this.container.ownerDocument.createElement(rendered.tag);
    element.dataset.nodeId = rendered.node.id;
    const entry: Entry = {
      element, rendered,
      state: { identity: rendered.identity, dirty: false, composing: false, reset: undefined, scrollTop: 0, scrollLeft: 0 },
    };
    attachBindings(element, () => entry.rendered.node, event => this.onInteraction?.(event), () => { entry.state.dirty = true; });
    element.addEventListener('compositionstart', () => { entry.state.composing = true; });
    element.addEventListener('compositionend', () => {
      entry.state.composing = false; entry.state.dirty = true;
      if (this.pending) { const pending = this.pending; this.pending = undefined; this.apply(pending); }
    });
    return entry;
  }

  private props(e: HTMLElement, rendered: RenderNode, previous: RenderNode) {
    const p = rendered.props;
    e.className = p.className;
    for (const key of Object.keys(previous.props.styles)) if (!(key in p.styles)) e.style.removeProperty(key);
    for (const [key, value] of Object.entries(p.styles)) e.style.setProperty(key, value);
    for (const key of Object.keys(previous.props.attributes)) if (!(key in p.attributes)) e.removeAttribute(key);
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
  }
}
