import type { DocumentState, InteractionSnapshot, StatePolicy } from '../engine/protocol.ts';
import { descendants } from '../engine/model.ts';
import { supportsCapture, validateInteraction } from '../engine/checkpoints.ts';
import { capture, restore, captureSelection } from './state.ts';
import type { LocalState, Reset } from './state.ts';
import { createRenderPlan } from './plan.ts';
import type { RenderNode } from './plan.ts';
import { applyRenderedProps } from './apply-props.ts';
import { entryScreenOf, screenPath, screensOf } from './flow.ts';
import { attachBindings } from '../kit/bindings.ts';
import { compatibleValue } from '../kit/constraints.ts';
import { updateChoice, updateSliderPaint } from '../kit/state.ts';
import type { Interaction } from '../kit/state.ts';

type Entry = { element: HTMLElement; state: LocalState; rendered: RenderNode; };
export type RestorePresentation = { scopeId: string; statePolicy: StatePolicy; interaction: InteractionSnapshot | null; };
export class DOMRenderer {
  private entries = new Map<string, Entry>();
  private pending?: { state: DocumentState; presentation?: RestorePresentation | null; };
  private appliedState?: DocumentState;
  get appliedRevision() { return this.appliedState?.revision ?? null; }
  resolveElement(nodeId: string) { return this.entries.get(nodeId)?.element; }
  readonly resets: Reset[] = [];
  onInteraction?: (event: Interaction) => void;
  /** Play mode: the screen being shown (undefined when not playing). View state only; it is never an edit and is never captured. */
  private playScreen?: string;
  get playing() { return this.playScreen !== undefined; }
  get currentScreen() { return this.playScreen; }
  constructor(readonly container: HTMLElement) {
    container.addEventListener('click', event => {
      const link = this.playing && event.target instanceof Element ? event.target.closest('[data-kit-navigate]') : null;
      if (link && link.getAttribute('aria-disabled') !== 'true') this.play(link.getAttribute('data-kit-navigate')!);
    });
  }
  /** Starts Play mode (at the entry screen unless one is named) or moves it to another screen. */
  play(screen?: string) {
    if (!this.appliedState) throw new Error('no applied revision');
    const target = screen ?? this.playScreen ?? entryScreenOf(this.appliedState);
    if (!screensOf(this.appliedState).some(s => s.id === target)) throw new Error(`unknown_screen: ${target}`);
    this.playScreen = target; this.paintPlay();
  }
  stop() { this.playScreen = undefined; this.paintPlay(); }
  private paintPlay() {
    const state = this.appliedState;
    // A screen the author removed meanwhile falls back to the entry screen.
    if (this.playScreen !== undefined && state && !screensOf(state).some(s => s.id === this.playScreen)) this.playScreen = entryScreenOf(state);
    const path = this.playScreen === undefined || !state ? null : screenPath(state, this.playScreen);
    for (const [id, entry] of this.entries) entry.element.toggleAttribute('data-fd-off', path !== null && !path.has(id));
  }
  validate(state: DocumentState) { createRenderPlan(state); }

  apply(input: DocumentState, presentation?: RestorePresentation | null): { deferred: boolean; resets: Reset[]; } {
    const plan = createRenderPlan(input);
    if (presentation?.statePolicy === 'restore-captured' && presentation.interaction) validateInteraction(presentation.interaction, plan.state, presentation.scopeId, false);
    // Preflight must finish even when composition defers the patch. An invalid command
    // must not replace a valid pending patch or clear last-good reset/dirty records.
    this.resets.length = 0;
    if ([...this.entries.values()].some(e => e.state.composing)) {
      this.pending = { state: plan.state, presentation };
      return { deferred: true, resets: [] };
    }
    const restoreSelection = captureSelection(this.container);
    // An iframe keeps activeElement after focus moves to the shell. Restoring
    // that stale focus steals comment-panel typing during a keyed move.
    const active = this.container.ownerDocument.hasFocus() ? this.container.ownerDocument.activeElement as HTMLElement | null : null;
    const states = new Map([...this.entries].map(([id, e]) => [id, capture(e.element, e.state)]));
    const next = new Map<string, Entry>();
    const restoreScope = presentation ? descendants(plan.state, presentation.scopeId) : new Set<string>();
    const visit = (id: string): HTMLElement => {
      const rendered = plan.nodes.get(id)!;
      const { node, identity } = rendered;
      const old = this.entries.get(id), saved = states.get(id);
      const compatible = old && saved?.identity === identity;
      const explicitReset = old && !restoreScope.has(id) && rendered.resetFingerprint.some((value, index) => value !== old.rendered.resetFingerprint[index]);
      const entry = compatible ? old : this.create(rendered);
      if (old && !compatible) this.resets.push({ nodeId: id, reason: 'control/binding/serializer changed' });
      if (explicitReset) this.resets.push({ nodeId: id, reason: 'explicit reset' });
      // Changed managed markup reloads its frame: a document, not a patch. Script state is not preserved.
      if (compatible && old.rendered.props.managed && old.rendered.props.managed.srcdoc !== rendered.props.managed?.srcdoc) this.resets.push({ nodeId: id, reason: 'managed HTML reloaded' });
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
    this.appliedState = plan.state;
    this.paintPlay();
    if (presentation?.statePolicy === 'restore-captured' && presentation.interaction) this.restoreState(presentation.interaction, presentation.scopeId);
    return { deferred: false, resets: [...this.resets] };
  }

  captureState(expectedRevision: string, scopeId: string): InteractionSnapshot {
    if (!this.appliedState || this.appliedRevision !== expectedRevision || [...this.entries.values()].some(e => e.state.composing)) throw new Error('capture revision is not fully rendered');
    const controls: InteractionSnapshot['controls'] = [];
    for (const id of descendants(this.appliedState, scopeId)) {
      const entry = this.entries.get(id)!;
      if (!supportsCapture(entry.rendered.node)) continue;
      const state = capture(entry.element, entry.state), type = entry.rendered.type;
      const value = ['Toggle', 'Checkbox'].includes(type) ? state.checked : state.value;
      if (value !== undefined) controls.push({ nodeId: id, identity: state.identity, serializerVersion: 1, value });
    }
    return { schemaVersion: 1, revision: expectedRevision, controls };
  }
  previewRestore(expectedRevision: string, candidate: DocumentState, scopeId: string, historical: InteractionSnapshot | null): Reset[] {
    if (!this.appliedState || this.appliedRevision !== expectedRevision || [...this.entries.values()].some(e => e.state.composing)) throw new Error('restore preview revision is not fully rendered');
    const plan = createRenderPlan(candidate), selected = descendants(candidate, scopeId), resets: Reset[] = [];
    const oldSelected = Object.hasOwn(this.appliedState.nodes, scopeId) ? descendants(this.appliedState, scopeId) : new Set<string>();
    for (const id of oldSelected) {
      const old = this.entries.get(id)!, next = plan.nodes.get(id);
      if (!selected.has(id) || !next) { resets.push({ nodeId: id, reason: 'removed' }); continue; }
      if (old.state.identity !== next.identity) { resets.push({ nodeId: id, reason: 'control/binding/serializer changed' }); continue; }
      const saved = capture(old.element, old.state);
      if (saved.dirty && saved.value !== undefined && !compatibleValue(saved.value, next.props.constraints)) resets.push({ nodeId: id, reason: 'constraints changed: incompatible dirty value' });
      if (saved.dirty && ((next.type === 'Picker' || next.type === 'PopUpButton') && !next.node.children.some(child => String(candidate.nodes[child].props.value ?? '') === saved.value) || saved.choice !== undefined && !next.node.children.some(child => String(candidate.nodes[child].props.value ?? child) === saved.choice))) resets.push({ nodeId: id, reason: 'selected option removed' });
    }
    if (historical) {
      validateInteraction(historical, candidate, scopeId, false);
      for (const control of historical.controls) {
        const next = plan.nodes.get(control.nodeId)!;
        if (typeof control.value === 'string' && (!compatibleValue(control.value, next.props.constraints) || ['Picker', 'PopUpButton'].includes(next.type) && !next.node.children.some(child => String(candidate.nodes[child].props.value ?? '') === control.value))) resets.push({ nodeId: control.nodeId, reason: 'captured value incompatible with constraints/options' });
      }
    }
    return resets;
  }
  restoreState(snapshot: InteractionSnapshot, scopeId: string) {
    if (!this.appliedState) throw new Error('no applied revision');
    const allowed = descendants(this.appliedState, scopeId);
    // Historical revision is deliberately retained on the capture; compatibility is
    // tested against the newly restored authored bindings, never relabeled as fresh.
    validateInteraction(snapshot, this.appliedState, scopeId, false);
    for (const control of snapshot.controls) {
      const entry = this.entries.get(control.nodeId);
      if (!entry || !allowed.has(control.nodeId)) continue;
      const e = entry.element, value = control.value;
      const compatible = typeof value !== 'string' || (compatibleValue(value, entry.rendered.props.constraints) && (!(e instanceof HTMLSelectElement) || [...e.options].some(o => o.value === value)));
      if (!compatible) { this.resets.push({ nodeId: control.nodeId, reason: 'captured value incompatible with constraints/options' }); continue; }
      entry.state = { ...entry.state, dirty: true, ...(typeof value === 'boolean' ? { checked: value } : { value }) };
      restore(e, entry.state); updateSliderPaint(e);
    }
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
      if (this.pending) { const pending = this.pending; this.pending = undefined; this.apply(pending.state, pending.presentation); }
    });
    return entry;
  }

  private props(e: HTMLElement, rendered: RenderNode, previous: RenderNode) { applyRenderedProps(e, rendered, previous); }
}
