import type { CanvasEngine } from '../engine/commit.ts';
import type { AnnotationCommand, DeliveryDescriptor, EngineCommand } from '../engine/protocol.ts';
import type { ElementSelection } from '../history/preview.ts';
import { AnnotationOverlay } from './overlay.ts';
type ViewThread = CanvasEngine['annotations'][number];
const TERMINAL = new Set(['delivered', 'acknowledged', 'failed', 'uncertain']);
const EXPLANATIONS: Record<string, string> = { queued: 'waiting for a supported receiver; retained locally', attempting: 'handoff in progress', delivered: 'channel accepted; receiver acknowledgment unavailable', acknowledged: 'receiver acknowledgment recorded', failed: 'receiver unavailable, unsupported or changed; retained in Canvas inbox', uncertain: 'handoff may have occurred; automatic retry disabled' };
export class AnnotationPanel {
  private picked: ElementSelection | null = null;
  private mode = false;
  private sending = false;
  private authorityButtons: HTMLButtonElement[] = [];
  private statuses = new Map<string, string>();
  private draft = document.createElement('textarea');
  private label = document.createElement('p');
  private list = document.createElement('div');
  private inbox = document.createElement('div');
  private status = document.createElement('p');
  private rows = new Map<string, { root: HTMLElement; text: HTMLElement; state: HTMLElement; replies: HTMLElement; resolve: HTMLButtonElement; draft: HTMLTextAreaElement }>();
  private overlay: AnnotationOverlay;
  constructor(root: HTMLElement, private engine: CanvasEngine, frame: HTMLIFrameElement,
    private apply: (command: EngineCommand) => Promise<void>, private preview: (message: Record<string, unknown>) => Promise<unknown>,
    private send: (action: DeliveryDescriptor['action'], selection: ElementSelection | null) => Promise<void>,
    private receipt: (id: string) => Promise<string>) {
    this.overlay = new AnnotationOverlay(frame);
    const title = document.createElement('h2'); title.textContent = 'Comments';
    const mode = this.button('Comment mode', async () => { this.mode = !this.mode; mode.setAttribute('aria-pressed', String(this.mode)); await preview({ kind: 'selection-mode', enabled: this.mode });
      // A pick belongs to Comment mode: leaving it drops the anchor and its label.
      if (!this.mode) { this.picked = null; this.label.textContent = ''; this.overlay.update(null); } });
    mode.setAttribute('aria-pressed', 'false');
    this.draft.setAttribute('aria-label', 'Comment text'); this.draft.maxLength = 8192;
    const add = this.button('Add comment', async () => {
      if (!this.mode || !this.picked) throw new Error('Select an element in Comment mode first.');
      await this.apply({ kind: 'annotation.create', eventId: crypto.randomUUID(), actorId: 'canvas-user', threadId: crypto.randomUUID(), nodeId: this.picked.nodeId,
        subjectRevision: this.picked.subjectRevision, text: this.draft.value, cropHash: null }); this.draft.value = ''; this.refresh();
    });
    const sendButton = this.button('Send comments', () => this.deliver('send-comments'), true);
    const revise = this.button('Revise selection', () => this.deliver('revise-selection'), true);
    this.authorityButtons = [sendButton, revise];
    this.status.setAttribute('role', 'status');
    const inboxTitle = document.createElement('h3'); inboxTitle.textContent = 'Canvas inbox';
    root.append(title, mode, this.label, this.draft, add, this.list, sendButton, revise, this.status, inboxTitle, this.button('Check delivery status', async () => { this.refresh(); }), this.inbox);
    this.refresh();
  }
  // The guard is set synchronously at the click, before any await, and cleared on every path.
  private async deliver(action: DeliveryDescriptor['action']) {
    if (this.sending) return;
    this.sending = true; for (const button of this.authorityButtons) button.disabled = true;
    try { await this.send(action, this.picked); }
    finally { this.sending = false; for (const button of this.authorityButtons) button.disabled = false; }
  }
  private button(label: string, action: () => Promise<void>, authority = false) {
    const button = document.createElement('button'); button.type = 'button'; button.textContent = label;
    button.addEventListener('click', event => {
      // MessageEvent.isTrusted is true even for programmatic child postMessage in WK.
      // Only this actual shell button's trusted activation can mint a native intent.
      if (authority && (!event.isTrusted || event.currentTarget !== button)) return;
      // The later clicks of one pointer multi-click gesture are not new sends, even when
      // the first send was already acknowledged. Keyboard activation reports detail 0.
      if (authority && event.detail > 1) return;
      void action().catch(error => { this.status.textContent = String(error); });
    }); return button;
  }
  geometry(selection: ElementSelection) { if (this.mode && this.picked?.nodeId === selection.nodeId) this.overlay.update(selection); }
  clearGeometry() { this.overlay.update(null); }
  // Shell pick events reach every panel. Only Comment mode may take one as its anchor.
  selection(selection: ElementSelection) { if (this.mode) this.pick(selection); }
  private pick(selection: ElementSelection) { this.picked = structuredClone(selection); this.label.textContent = `${selection.nodeId} · rendered ${selection.subjectRevision}`; if (this.mode) this.overlay.update(selection); }
  refresh() {
    for (const thread of this.engine.annotations) this.row(thread);
    this.inbox.replaceChildren();
    for (const message of this.engine.feedback) {
      const row = document.createElement('details'), summary = document.createElement('summary'), body = document.createElement('pre');
      summary.textContent = `${message.action} · ${message.messageId} · checking status`; row.append(summary, body); this.inbox.append(row);
      // Context remains in the semantic event and durable blob; inbox pickup is explicit.
      // The JSON is rendered when the row is opened, not on every refresh.
      row.addEventListener('toggle', () => { if (row.open && !body.textContent) body.textContent = JSON.stringify(this.engine.feedbackContext(message.messageId), null, 2); });
      const known = this.statuses.get(message.messageId);
      if (known && TERMINAL.has(known)) { summary.textContent = this.describe(message.action, known); continue; }
      void this.receipt(message.messageId).then(status => { this.statuses.set(message.messageId, status); summary.textContent = this.describe(message.action, status); })
        .catch(() => { summary.textContent = `${message.action} · status unavailable; retained in Canvas inbox`; });
    }
  }
  private describe(action: string, status: string) {
    return `${action} · ${status} (${EXPLANATIONS[status] ?? 'retained locally'})`;
  }
  private row(thread: ViewThread) {
    let row = this.rows.get(thread.threadId);
    if (!row) {
      const root = document.createElement('article'), text = document.createElement('p'), state = document.createElement('small'), replies = document.createElement('div'), draft = document.createElement('textarea');
      draft.setAttribute('aria-label', 'Reply text'); draft.maxLength = 8192;
      const reply = this.button('Reply', async () => { await this.change({ kind: 'annotation.reply', eventId: crypto.randomUUID(), actorId: 'canvas-user', threadId: thread.threadId, text: draft.value }); draft.value = ''; });
      const resolve = this.button('Resolve', async () => { const current = this.engine.annotations.find(t => t.threadId === thread.threadId)!; await this.change({ kind: current.status === 'open' ? 'annotation.resolve' : 'annotation.reopen', eventId: crypto.randomUUID(), actorId: 'canvas-user', threadId: thread.threadId }); });
      const anchor = this.button('Show anchor', async () => { const result = await this.preview({ kind: 'highlight', nodeId: thread.nodeId }); if (result) this.pick(result as ElementSelection); });
      root.append(text, state, replies, draft, reply, resolve, anchor); this.list.append(root);
      row = { root, text, state, replies, resolve, draft }; this.rows.set(thread.threadId, row);
    }
    row.text.textContent = thread.text; row.state.textContent = `${thread.status} · ${thread.orphan ? 'Orphan · ' : ''}${thread.fallback.label} · ${thread.subjectRevision}`;
    row.replies.replaceChildren(...thread.replies.map(reply => { const p = document.createElement('p'); p.textContent = reply.text; return p; }));
    row.resolve.textContent = thread.status === 'open' ? 'Resolve' : 'Reopen';
  }
  private async change(command: AnnotationCommand) { await this.apply(command); this.refresh(); }
}
