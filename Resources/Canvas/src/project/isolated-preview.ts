import type { DocumentState, InteractionSnapshot } from '../engine/protocol.ts';
import type { ElementSelection } from '../history/preview.ts';
import type { IsolatedWebAdapter } from './isolated.ts';
// Translates the shell's preview messages (the ones it sends to the built-in preview frame) into adapter
// operations, so history, comments and checkpoints keep one code path whichever renderer is active. Like
// the built-in preview, failures come back as `{ error }` so a refused render never undoes a commit.
type Update = { state: DocumentState; presentation?: unknown };
const message = (error: unknown) => String((error as { message?: string })?.message ?? error);
export class IsolatedPreview {
  private adapter: IsolatedWebAdapter;
  private selected: (selection: ElementSelection) => void;
  private timer: ReturnType<typeof setInterval> | undefined;
  private schedule: typeof setInterval;
  private polling = false;
  constructor(adapter: IsolatedWebAdapter, selected: (selection: ElementSelection) => void, schedule: typeof setInterval = setInterval) {
    this.adapter = adapter; this.selected = selected; this.schedule = schedule;
  }
  private async selection(nodeId: string): Promise<ElementSelection | null> {
    const found = await this.adapter.resolveElement(nodeId), revision = this.adapter.appliedRevision;
    return found?.bounds && revision ? { kind: 'selection.changed', nodeId, subjectRevision: revision, bounds: found.bounds } : null;
  }
  /** One look for a click the user made in the adapter view while picking. */
  async pollOnce() {
    if (this.polling) return; this.polling = true;
    try {
      const picked = await this.adapter.takePick(), revision = this.adapter.appliedRevision;
      if (picked && revision) this.selected({ kind: 'selection.changed', nodeId: picked.nodeId, subjectRevision: revision, bounds: picked.bounds });
    } catch { /* a missed poll is retried */ } finally { this.polling = false; }
  }
  stop() { if (this.timer !== undefined) clearInterval(this.timer); this.timer = undefined; }
  async call(input: Record<string, unknown>): Promise<unknown> {
    try {
      switch (input.kind) {
        case 'revision': return { revision: this.adapter.appliedRevision };
        case 'render': { const r = await this.adapter.apply(input.state as DocumentState, input.presentation); return { ...r }; }
        case 'render-updates': {
          const resets: { nodeId: string; reason: string }[] = [];
          for (const update of input.updates as Update[]) resets.push(...(await this.adapter.apply(update.state, update.presentation)).resets);
          return { deferred: false, resets, revision: this.adapter.appliedRevision };
        }
        case 'capture': return await this.adapter.captureState(input.revision as string, input.scopeId as string);
        // The adapter has no way to preview which private values a restore would discard.
        case 'restore-preview': return [];
        case 'restore-state': {
          if (this.adapter.capabilities.stateCapture) for (const snapshot of input.snapshots as InteractionSnapshot[]) await this.adapter.restoreState(snapshot, input.scopeId as string);
          return { resets: [], revision: this.adapter.appliedRevision };
        }
        case 'selection-mode': {
          const enabled = input.enabled === true;
          await this.adapter.setPickMode(enabled);
          this.stop();
          if (enabled) this.timer = this.schedule(() => { void this.pollOnce(); }, 150);
          return { enabled };
        }
        case 'highlight': {
          const nodeId = typeof input.nodeId === 'string' ? input.nodeId : null;
          await this.adapter.highlight(nodeId);
          return nodeId ? await this.selection(nodeId) : null;
        }
        default: return { error: `adapter_unsupported: ${String(input.kind)} needs the built-in renderer` };
      }
    } catch (error) { return { error: message(error) }; }
  }
}
