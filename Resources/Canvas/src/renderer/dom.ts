import type { DocumentState, PreviewNode } from '../engine/protocol.ts';
import { validateDocument } from '../engine/model.ts';
import { capture, restore, controlIdentity, captureSelection } from './state.ts';
import type { LocalState, Reset } from './state.ts';
const tags: Record<string, string> = {
  document: 'main', VStack: 'div', HStack: 'div', ZStack: 'div', text: 'span', Text: 'span',
  Button: 'button', TextField: 'input', SearchField: 'input', SecureField: 'input', TextEditor: 'textarea',
  Toggle: 'input', Checkbox: 'input', Picker: 'select', Option: 'option', DisclosureGroup: 'details',
  Summary: 'summary', ScrollView: 'div', Divider: 'hr', ProgressView: 'progress', Spacer: 'div',
};
type Entry = { element: HTMLElement; state: LocalState; node: PreviewNode };
export class DOMRenderer {
  private entries = new Map<string, Entry>();
  private pending?: DocumentState;
  private mounted?: DocumentState;
  readonly resets: Reset[] = [];
  constructor(readonly container: HTMLElement) {}
  validate(state: DocumentState) {
    validateDocument(state);
    for (const node of Object.values(state.nodes)) {
      if (!Object.hasOwn(tags, node.type)) throw new Error(`unsupported_component: ${node.type}`);
      for (const key of ['width', 'height', 'gap', 'padding']) if (node.props[key] !== undefined && (typeof node.props[key] !== 'number' || !Number.isFinite(node.props[key]) || (node.props[key] as number) < 0 || (node.props[key] as number) > 10000)) throw new Error(`invalid_layout: ${key}`);
      if (node.type === 'TextField' && node.props.inputType !== undefined && !['text', 'email', 'number', 'url', 'tel'].includes(String(node.props.inputType))) throw new Error('unsupported input type');
    }
  }
  apply(state: DocumentState): { deferred: boolean; resets: Reset[] } {
    // Validate the entire plan before touching live DOM so a bad late node cannot erase last-good UI.
    this.validate(state);
    this.resets.length = 0;
    if ([...this.entries.values()].some(e => e.state.composing)) {
      this.pending = structuredClone(state); return { deferred: true, resets: [] };
    }
    const restoreSelection = captureSelection(this.container);
    const active = this.container.ownerDocument.activeElement as HTMLElement | null;
    const states = new Map([...this.entries].map(([id, e]) => [id, capture(e.element, e.state)]));
    const next = new Map<string, Entry>();
    const visit = (id: string): HTMLElement => {
      const node = state.nodes[id]; const old = this.entries.get(id); const saved = states.get(id);
      const identity = controlIdentity(node);
      const compatible = old && saved?.identity === identity;
      const explicitReset = old && ['valueReset', 'value', 'checked'].some(key => JSON.stringify(old.node.props[key] ?? null) !== JSON.stringify(node.props[key] ?? null));
      const entry = compatible ? old : this.create(node, identity);
      if (old && !compatible) this.resets.push({ nodeId: id, reason: 'control/binding/serializer changed' });
      if (explicitReset) this.resets.push({ nodeId: id, reason: 'explicit reset' });
      const e = entry.element;
      this.props(e, node);
      const desired = node.children.map(visit);
      // Insert only changed positions. Re-appending every node blurs inputs and interrupts selection.
      desired.forEach((child, index) => { if (e.children[index] !== child) e.insertBefore(child, e.children[index] ?? null); });
      for (const child of [...e.children]) if (!desired.includes(child as HTMLElement)) child.remove();
      let preserve = compatible && saved && !explicitReset;
      if (preserve && saved && e instanceof HTMLSelectElement && saved.value !== undefined && ![...e.options].some(o => o.value === saved.value)) {
        preserve = false; this.resets.push({ nodeId: id, reason: 'selected option removed' });
      }
      if (preserve && saved) {
        // Authored defaults may evolve without discarding a compatible dirty value.
        restore(e, { ...saved, value: saved.dirty ? saved.value : undefined, checked: saved.dirty ? saved.checked : undefined });
        entry.state = saved;
      } else entry.state = { identity, dirty: false, composing: false, reset: node.props.valueReset, scrollTop: 0, scrollLeft: 0 };
      entry.node = structuredClone(node); next.set(id, entry); return e;
    };
    const root = visit(state.rootId);
    if (this.container.firstElementChild !== root) this.container.replaceChildren(root);
    for (const [id, old] of this.entries) if (!next.has(id)) { old.element.remove(); this.resets.push({ nodeId: id, reason: 'removed' }); }
    this.entries = next;
    if (active && this.container.contains(active) && active.ownerDocument.activeElement !== active) active.focus({ preventScroll: true });
    // Scroll/caret are restored after all moves and layout; no rAF needed for hidden views.
    for (const entry of next.values()) {
      const saved = states.get(entry.node.id);
      if (saved && saved.identity === entry.state.identity && !this.resets.some(r => r.nodeId === entry.node.id)) restore(entry.element, { ...saved, value: saved.dirty ? saved.value : undefined, checked: saved.dirty ? saved.checked : undefined });
    }
    restoreSelection?.();
    this.mounted = structuredClone(state);
    return { deferred: false, resets: [...this.resets] };
  }
  private create(node: PreviewNode, identity: string): Entry {
    const element = document.createElement(tags[node.type]); element.dataset.nodeId = node.id;
    const entry: Entry = { element, node, state: { identity, dirty: false, composing: false, reset: undefined, scrollTop: 0, scrollLeft: 0 } };
    element.addEventListener('input', () => { entry.state.dirty = true; });
    element.addEventListener('change', () => { entry.state.dirty = true; });
    element.addEventListener('compositionstart', () => { entry.state.composing = true; });
    element.addEventListener('compositionend', () => {
      entry.state.composing = false; entry.state.dirty = true;
      if (this.pending) { const pending = this.pending; this.pending = undefined; this.apply(pending); }
    });
    return entry;
  }
  private props(e: HTMLElement, node: PreviewNode) {
    const p = node.props;
    e.className = `canvas-${node.type}`;
    e.style.display = ['document', 'VStack', 'HStack', 'ZStack'].includes(node.type) ? 'flex' : '';
    e.style.flexDirection = node.type === 'HStack' ? 'row' : 'column';
    for (const key of ['width', 'height', 'gap', 'padding'] as const) e.style[key] = typeof p[key] === 'number' ? `${p[key]}px` : '';
    e.style.overflow = node.type === 'ScrollView' ? 'auto' : '';
    e.style.flex = node.type === 'Spacer' ? '1' : '';
    if (['text', 'Text', 'Button', 'Option', 'Summary'].includes(node.type)) {
      const text = String(p.text ?? p.label ?? '');
      if (!node.children.length && e.textContent !== text) e.textContent = text;
    }
    if (typeof p.accessibilityLabel === 'string') e.setAttribute('aria-label', p.accessibilityLabel); else e.removeAttribute('aria-label');
    if (e instanceof HTMLInputElement) {
      const type = node.type === 'SecureField' ? 'password' : node.type === 'SearchField' ? 'search' : ['Toggle', 'Checkbox'].includes(node.type) ? 'checkbox' : String(p.inputType ?? 'text');
      if (e.type !== type) e.type = type;
      e.defaultValue = String(p.defaultValue ?? '');
      e.checked = Boolean(p.checked ?? false);
    }
    if (e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement || e instanceof HTMLSelectElement || e instanceof HTMLButtonElement) e.disabled = p.disabled === true;
    if (e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement) {
      e.placeholder = String(p.placeholder ?? '');
      if (!this.entries.get(node.id)?.state.composing) e.value = String(p.value ?? p.defaultValue ?? '');
    }
    if (e instanceof HTMLOptionElement) e.value = String(p.value ?? p.text ?? '');
    if (e instanceof HTMLSelectElement && typeof p.value === 'string') e.value = p.value;
    if (e instanceof HTMLDetailsElement && !this.entries.has(node.id)) e.open = p.expanded === true;
  }
}
