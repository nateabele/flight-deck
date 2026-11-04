import type { DocumentState, HistoryRequest, StatePolicy } from '../engine/protocol.ts';
import type { HistoryPlan, historyView } from '../engine/branches.ts';
import type { ElementSelection } from './preview.ts';

type View = ReturnType<typeof historyView>;
type Model = { state: DocumentState; scopes: string[]; view: View };
type Reply = { refusal?: { code: string; message: string }; plan?: HistoryPlan; comparison?: { before: DocumentState; after: DocumentState | null } };
export class HistoryPanel {
  private scope = document.createElement('select');
  private checkpoints = document.createElement('select');
  private lineage = document.createElement('select');
  private branch = document.createElement('select');
  private policy = document.createElement('select');
  private parent = document.createElement('select');
  private anchor = document.createElement('select');
  private grouping = document.createElement('select');
  private label = document.createElement('input');
  private capture = document.createElement('input');
  private message = document.createElement('p');
  private detail = document.createElement('pre');
  private provenance = document.createElement('p');
  private applyButton!: HTMLButtonElement;
  private buttons: HTMLButtonElement[] = [];
  private plan: HistoryPlan | null = null;
  private lastRequest: HistoryRequest | null = null;
  private pending = false;
  private picking = false;
  constructor(private root: HTMLElement, private model: (scope: string) => Model,
    private invoke: (command: unknown) => Promise<Reply>, private preview: (message: Record<string, unknown>) => Promise<unknown>) {
    const title = document.createElement('h2'); title.textContent = 'History'; root.append(title);
    this.message.setAttribute('role', 'status'); this.message.setAttribute('aria-live', 'polite');
    this.field('History scope', this.scope); this.scope.onchange = () => { this.invalidateComparison(true); void this.preview({ kind: 'comparison-end' }); this.refresh(); };
    this.button('Pick scope', async () => { this.picking = !this.picking; await preview({ kind: 'selection-mode', enabled: this.picking }); this.message.textContent = this.picking ? 'Click a preview element to select its rendered scope' : 'Scope picking off'; });
    this.field('Checkpoint', this.checkpoints); this.checkpoints.onchange = () => { this.invalidateComparison(true); if (this.checkpoints.value) void this.run(() => this.compare('select', this.checkpoints.value)); };
    this.button('Back', () => this.compare('back'));
    this.field('Forward lineage', this.lineage); this.lineage.onchange = () => this.targetChanged('forward', this.lineage.value || null); this.button('Forward', () => this.compare('forward', this.lineage.value || null));
    this.button('Undo restore', () => this.compare('undo'));
    this.field('Branch', this.branch); this.branch.onchange = () => this.targetChanged('branch', this.branch.value || null); this.button('Compare branch tip', () => this.compare('branch', this.branch.value));
    this.field('State policy', this.policy); this.policy.onchange = () => this.invalidateComparison(); this.options(this.policy, [['preserve-compatible', 'Preserve compatible current state'], ['restore-captured', 'Restore explicitly captured state']]);
    this.field('Insertion parent', this.parent); this.parent.onchange = () => { this.refreshAnchors(); this.invalidateComparison(); };
    this.field('Insertion anchor', this.anchor); this.anchor.onchange = () => this.invalidateComparison();
    this.button('Refresh comparison', async () => { if (this.lastRequest) await this.compare(this.lastRequest.direction, this.lastRequest.targetId); else if (this.checkpoints.value) await this.compare('select', this.checkpoints.value); });
    this.applyButton = this.button('Apply comparison', async () => {
      if (!this.plan || this.plan.conflicts.length) return;
      if (!this.matchesRequest(this.plan.request)) { this.invalidateComparison(); return; }
      const original = this.plan;
      const reply = await invoke({ kind: 'history.apply', request: original.request, planHash: original.planHash });
      if (reply.refusal) {
        this.message.textContent = `Refused: ${reply.refusal.message}. Refresh comparison and review before Apply.`;
        this.plan = null; this.applyButton.disabled = true;
        // Show a fresh comparison, but never apply it as part of the refused click.
        if (['stale', 'restore-conflict'].includes(reply.refusal.code)) await this.compare(original.request.direction, original.request.targetId, true);
        return;
      }
      await this.leave(); this.message.textContent = 'Restore committed; original tips retained. Undo restore is available.'; this.refresh();
    });
    this.button('Leave comparison', () => this.leave());
    this.field('Checkpoint label', this.label); this.label.maxLength = 200;
    this.field('Group under checkpoint', this.grouping);
    this.capture.type = 'checkbox'; this.field('Capture supported state', this.capture);
    this.button('Create checkpoint', async () => {
      const m = this.current(), id = `cp-${crypto.randomUUID()}`;
      const reply = await invoke({ kind: 'checkpoint.create', eventId: id, actorId: 'canvas-user', checkpointId: id,
        scopeId: this.scope.value, expectedRevision: m.state.revision, label: this.label.value || 'Checkpoint', parentCheckpointId: this.grouping.value || null, capture: this.capture.checked ? 'supported' : null });
      this.result(reply, 'Checkpoint retained'); this.refresh();
    });
    this.button('Fork branch', async () => {
      const id = `branch-${crypto.randomUUID()}`;
      const reply = await invoke({ kind: 'branch.fork', eventId: id, actorId: 'canvas-user', branchId: id, label: this.label.value || 'Fork', expectedRevision: this.current().state.revision });
      this.result(reply, 'Branch forked; original tip retained'); this.refresh();
    });
    root.append(this.provenance, this.message, this.detail); this.refresh();
  }
  private field(label: string, element: HTMLElement) { element.setAttribute('aria-label', label); const wrapper = document.createElement('label'); wrapper.append(document.createTextNode(label), element); this.root.append(wrapper); }
  private button(name: string, work: () => Promise<unknown>) { const button = document.createElement('button'); button.textContent = name; button.type = 'button'; button.onclick = () => { void this.run(work); }; this.buttons.push(button); this.root.append(button); return button; }
  private options(select: HTMLSelectElement, values: string[][], value = select.value) { select.replaceChildren(...values.map(([v, label]) => new Option(label, v))); if (values.some(v => v[0] === value)) select.value = value; }
  private current() { return this.model(this.scope.value); }
  private result(reply: Reply, success: string) { this.message.textContent = reply.refusal ? `Refused: ${reply.refusal.message}` : success; }
  private async run(work: () => Promise<unknown>) {
    if (this.pending) return;
    this.pending = true; this.buttons.forEach(b => b.disabled = true); this.root.querySelectorAll<HTMLInputElement | HTMLSelectElement>('input,select').forEach(e => e.disabled = true);
    try { await work(); } catch (error) { this.message.textContent = `Refused: ${String(error)}`; }
    finally { this.pending = false; this.root.querySelectorAll<HTMLInputElement | HTMLSelectElement>('input,select').forEach(e => e.disabled = false); this.buttons.forEach(b => b.disabled = false); this.applyButton.disabled = !this.plan || !!this.plan.conflicts.length || !this.matchesRequest(this.plan.request); }
  }
  refresh() {
    const m = this.current();
    this.options(this.scope, m.scopes.map(id => [id, `${id}${Object.hasOwn(m.state.nodes, id) ? '' : ' (deleted, retained)'}`]), this.scope.value || m.state.rootId);
    const { view, state } = this.current();
    this.options(this.checkpoints, [['', 'Select a checkpoint'], ...view.entries.map(e => [e.checkpointId, `${e.label}${e.parentCheckpointId ? ` · grouped under ${e.parentCheckpointId}` : ''}`])]);
    this.options(this.lineage, [['', 'Choose forward lineage'], ...view.forward.map(e => [e.id, e.label])]);
    this.options(this.branch, view.branches.map(b => [b.id, `${b.label}${b.id === state.branchId ? ' (current)' : ''}`]), this.branch.value || state.branchId);
    this.options(this.grouping, [['', 'No grouping'], ...view.entries.filter(e => e.checkpointScopeId !== this.scope.value).map(e => [e.checkpointId, e.label])]);
    this.options(this.parent, [['', 'Choose an existing parent'], ...Object.keys(state.nodes).filter(id => id !== this.scope.value).map(id => [id, id])]);
    this.refreshAnchors();
    this.provenance.textContent = `${view.mixedProvenance ? 'Mixed provenance' : 'Scope provenance'} · ${view.dirty ? 'working edits since checkpoint' : 'checkpoint cursor'} ${view.cursorId ?? 'none'}\n` + view.provenance.map(p => `${p.scopeId} ← ${p.checkpointId} (${p.eventId})`).join('\n');
    if (this.plan && this.plan.request.expectedRevision !== state.revision) {
      this.plan = null; this.message.textContent = 'Comparison is stale after an authored change. Refresh comparison and review before Apply.';
    }
    if (this.plan && !this.matchesRequest(this.plan.request)) this.invalidateComparison();
    this.applyButton.disabled = this.pending || !this.plan || !!this.plan.conflicts.length;
    void this.preview({ kind: 'highlight', nodeId: this.scope.value });
  }
  private refreshAnchors() {
    const parent = this.current().state.nodes[this.parent.value];
    this.options(this.anchor, [['', 'Append (explicit parent required)'], ...(parent?.children ?? []).map(id => [id, id])]);
  }
  selection(selection: ElementSelection) {
    const m = this.current(); if (!m.scopes.includes(selection.nodeId)) return;
    if (this.scope.value !== selection.nodeId) this.invalidateComparison(true);
    this.scope.value = selection.nodeId; this.refresh();
    this.message.textContent = `Selected ${selection.nodeId} at rendered revision ${selection.subjectRevision}`;
  }
  private invalidateComparison(clearTarget = false) {
    // The native planner validates the submitted request, not the controls a user
    // changed afterwards. Never leave an old captured-state policy enabled as Apply.
    this.plan = null; this.applyButton.disabled = true; this.detail.textContent = '';
    if (clearTarget) this.lastRequest = null;
    this.message.textContent = 'Comparison settings changed. Refresh comparison and review before Apply.';
  }
  private targetChanged(direction: HistoryRequest['direction'], targetId: string | null) {
    if (this.lastRequest?.direction === direction) this.lastRequest = { ...this.lastRequest, targetId };
    this.invalidateComparison();
  }
  private matchesRequest(request: HistoryRequest) {
    const state = this.current().state;
    if (request.scopeId !== this.scope.value || request.statePolicy !== this.policy.value || request.expectedRevision !== state.revision) return false;
    const insertion = !Object.hasOwn(state.nodes, this.scope.value) && this.parent.value ? { parentId: this.parent.value, beforeId: this.anchor.value || null } : null;
    if (request.insertion?.parentId !== insertion?.parentId || request.insertion?.beforeId !== insertion?.beforeId) return false;
    const target = request.direction === 'select' ? this.checkpoints.value : request.direction === 'branch' ? this.branch.value : request.direction === 'forward' ? this.lineage.value : undefined;
    return target === undefined || (target || null) === request.targetId;
  }
  private async compare(direction: HistoryRequest['direction'], targetId: string | null = null, stale = false) {
    const m = this.current();
    const request: HistoryRequest = { eventId: `history-${crypto.randomUUID()}`, actorId: 'canvas-user', scopeId: this.scope.value,
      direction, targetId, expectedRevision: m.state.revision, statePolicy: this.policy.value as StatePolicy,
      insertion: !Object.hasOwn(m.state.nodes, this.scope.value) && this.parent.value ? { parentId: this.parent.value, beforeId: this.anchor.value || null } : null };
    this.lastRequest = request;
    const result = await this.invoke({ kind: 'history.preview', request });
    if (result.refusal || !result.plan) { this.plan = null; this.result(result, ''); return; }
    if (!this.matchesRequest(request)) { this.invalidateComparison(); return; }
    this.plan = result.plan;
    this.message.textContent = (stale ? 'Previous Apply refused. Fresh comparison: review and click Apply again. ' : 'Read-only comparison. ') + (this.plan.conflicts.map(c => c.explanation).join('; ') || 'Apply commits only the selected scope.');
    this.detail.textContent = JSON.stringify({ sourceCheckpoint: this.plan.sourceCheckpointId, beforeHash: this.plan.beforeHash, afterHash: this.plan.afterHash,
      conflicts: this.plan.conflicts, discardedState: this.plan.restore?.discardedState ?? [], dependencyResolution: this.plan.restore?.dependencyResolution ?? null }, null, 2);
    if (result.comparison?.after) {
      // The preview declines to draw it while Play is on: then there is no comparison on screen to apply.
      const shown = await this.preview({ kind: 'comparison', ...result.comparison, scopeId: this.scope.value }) as { ignored?: string } | undefined;
      if (shown?.ignored) { this.invalidateComparison(); this.message.textContent = 'Comparison not shown: Play is on. Leave Play, then compare again.'; }
    }
  }
  /** The preview ended the comparison (entering Play): nothing is shown, so nothing is left to Apply. */
  markComparisonEnded() { this.plan = null; this.applyButton.disabled = true; }
  private async leave() { this.plan = null; this.applyButton.disabled = true; await this.preview({ kind: 'comparison-end' }); }
}
