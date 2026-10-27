import { HistoryPanel } from './history/panel.ts';
import { selectionSchema } from './history/preview.ts';
import { createBundledKitReader, captureKitResources } from './kit/resources.ts';
import { CanvasEngine } from './engine/commit.ts';
import { createDocument } from './engine/model.ts';
import { createCanvasHost } from './host/bridge.ts';
import type { NativeTransport } from './host/bridge.ts';
import { engineQuerySchema, interactionSnapshotSchema } from './engine/protocol.ts';
import type { EngineLease } from './engine/protocol.ts';
import { createRenderPlan } from './renderer/plan.ts';
import type { RestorePreview } from './engine/restore.ts';
import { currentScopeHash } from './engine/restore.ts';

declare global { interface Window { flightdeckCanvas: typeof api; } }
const native = window as unknown as { webkit: { messageHandlers: { canvas: { postMessage(value: string): Promise<string>; }; }; }; };
let engine: CanvasEngine | undefined;
let busy = false;
let historyPanel: HistoryPanel | undefined;
let readKit: ReturnType<typeof createBundledKitReader> | undefined;
const frame = document.querySelector('iframe')!;
const status = document.querySelector('#status')!;
let frameReady: () => void;
const loaded = new Promise<void>(resolve => { frameReady = resolve; });
const nonce = Array.from(crypto.getRandomValues(new Uint32Array(4)), n => n.toString(16)).join('-');
let request = 0;
const pending = new Map<number, { resolve: (value: unknown) => void; timer: ReturnType<typeof setTimeout>; }>();
window.addEventListener('message', event => {
  if (event.source !== frame.contentWindow || event.origin !== 'null' || event.data?.channel !== 'canvas-preview-1' || event.data.nonce !== nonce) return;
  if (event.data.kind === 'loaded') { frameReady(); return; }
  if (event.data.kind === 'selection.changed') {
    const { channel: _, nonce: __, ...payload } = event.data; const selection = selectionSchema.safeParse(payload);
    if (selection.success) historyPanel?.selection(selection.data); return;
  }
  const task = pending.get(event.data.request);
  if (task) { clearTimeout(task.timer); pending.delete(event.data.request); task.resolve(event.data.result); }
});
// Custom-scheme origins serialize differently across WebKit versions. The sandbox is
// opaque; bind the channel to this exact frame and a per-mount nonce, never native authority.
frame.addEventListener('load', () => frame.contentWindow!.postMessage({ channel: 'canvas-preview-1', kind: 'connect', nonce }, '*'));
frame.src = 'preview.html';
async function previewCall(message: Record<string, unknown>) {
  await loaded;
  const id = ++request;
  const result = await new Promise<unknown>(resolve => {
    const timer = setTimeout(() => { pending.delete(id); resolve({ error: 'preview_timeout' }); }, 5000);
    pending.set(id, { resolve, timer });
    frame.contentWindow!.postMessage({ ...message, channel: 'canvas-preview-1', nonce, request: id }, '*');
  });
  return result;
}
async function render() {
  if (engine!.renderStatus.readOnly) {
    status.textContent = 'Read-only: ' + engine!.renderStatus.reasons.join('; ');
    return { readOnly: true, reasons: engine!.renderStatus.reasons };
  }
  const applied = await previewCall({ kind: 'revision' }) as { revision: string | null };
  const updates = engine!.presentationUpdates(applied.revision);
  // Catch up committed transitions, not the retried command: an ack-lost restore may
  // be unseen, already rendered, or followed by newer edits. Captures apply only once.
  const result = await previewCall({ kind: 'render-updates', updates });
  const report = result as { error?: string; resets?: unknown[]; deferred?: boolean; revision?: string; };
  status.textContent = `Committed ${engine!.lastSeq} · ` + (report.error ? `Render refused: ${report.error} (previous preview retained)` : report.deferred ? 'Waiting for text composition' : report.resets?.length ? `${report.resets.length} interaction state reset(s)` : engine!.state.revision);
  return result;
}
const transport: NativeTransport = async message => {
  const reply = await native.webkit.messageHandlers.canvas.postMessage(JSON.stringify(message));
  const value = JSON.parse(reply);
  if (value.error) throw Object.assign(new Error(value.message), { code: value.error });
  return value;
};
const api = {
  async kitResourceStatus() {
    if (!readKit) throw new Error('engine_not_ready');
    const manifest = JSON.parse(new TextDecoder().decode(await readKit('kit-manifest.json')));
    const result = await captureKitResources(manifest, readKit);
    return JSON.stringify({ manifest: result.manifest, dependencyHash: result.dependencyHash, count: result.blobs.length });
  },
  inspect() { if (!engine) throw new Error("engine_not_ready"); return JSON.stringify({ state: engine.state, lastSeq: engine.lastSeq, checkpoints: checkpointSummaries(), history: engine.history, renderStatus: engine.renderStatus }); },
  async boot(input: { canvasId: string; documentId: string; sessionId: string; lease: EngineLease; }) {
    if (engine || busy) throw new Error('engine already booted');
    busy = true;
    try {
      const host = createCanvasHost(input.canvasId, input.lease, transport);
      readKit = createBundledKitReader(input.canvasId, input.lease, transport);
      // Initial document and every replay rule live in TS. Swift supplies only registered IDs.
      engine = await CanvasEngine.open(host, input.canvasId, { lease: input.lease, initial: createDocument(input.documentId), sessionId: input.sessionId, resourceReader: readKit,
        captureInteraction: async (revision, scopeId) => {
          const result = await previewCall({ kind: 'capture', revision, scopeId });
          if ((result as { error?: string })?.error) throw new Error(String((result as { error: string }).error));
          return interactionSnapshotSchema.parse(result);
        }, preflight: state => { createRenderPlan(state); },
        previewInteraction: async (revision, state, scopeId, interaction) => {
          const result = await previewCall({ kind: 'restore-preview', revision, state, scopeId, interaction });
          if ((result as { error?: string })?.error) throw new Error(String((result as { error: string }).error));
          return result as RestorePreview['discardedState'];
        } });
      const rendered = await render();
      historyPanel = new HistoryPanel(document.querySelector('#history')!, scope => ({ state: engine!.state, scopes: engine!.historyScopes, view: engine!.historyView(scope || engine!.state.rootId) }),
        async command => JSON.parse(await api.apply(JSON.stringify(command))), previewCall);
      if (!engine.renderStatus.readOnly && engine.recoveredInteractions.length) {
        const recovered = await previewCall({ kind: 'restore-state', scopeId: engine.state.rootId, snapshots: engine.recoveredInteractions });
        if ((recovered as { error?: string })?.error) throw new Error(String((recovered as { error: string }).error));
      }
      return JSON.stringify({ validated: true, seq: engine.lastSeq, revision: engine.state.revision, rendered });
    } finally { busy = false; }
  },
  async apply(json: string) {
    if (!engine || busy) throw Object.assign(new Error('Retry after ready'), { code: 'engine_not_ready' });
    busy = true;
    try {
      const command = JSON.parse(json);
      const query = engineQuerySchema.safeParse(command);
      if (query.success && query.data.kind === 'history.list') return JSON.stringify({ ...engine.historyView(query.data.scopeId), lastSeq: engine.lastSeq });
      if (query.success && query.data.kind === 'history.preview') {
        const plan = await engine.previewHistory(query.data.request);
        return JSON.stringify({ plan, comparison: engine.historyComparison(plan.planHash), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      }
      if (query.success && query.data.kind === 'checkpoint.list') return JSON.stringify({ checkpoints: checkpointSummaries(), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      if (query.success && query.data.kind === 'checkpoint.inspect') {
        return JSON.stringify({ ...await engine.inspectCheckpoint(query.data.checkpointId), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      }
      if (query.success && query.data.kind === 'restore.preview') {
        const plan = await engine.previewRestore(query.data.request);
        return JSON.stringify({ plan, revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      }
      if (query.success && query.data.kind === 'scope.inspect') return JSON.stringify({ scopeId: query.data.scopeId, scopeHash: currentScopeHash(engine.state, query.data.scopeId), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      const ack = await engine.submit(command);
      // Rendering follows durable acceptance. A renderer refusal retains its last-good DOM.
      const rendered = await render();
      historyPanel?.refresh();
      return JSON.stringify({ ...ack, revision: engine.state.revision, branchId: engine.state.branchId, rendered });
    } catch (error) {
      const refusal = error as { code?: string; message?: string; };
      status.textContent = `Refused: ${refusal.message ?? String(error)}`;
      return JSON.stringify({ refusal: { code: refusal.code ?? 'invalid_command', message: refusal.message ?? String(error) } });
    } finally { busy = false; }
  },
};
function checkpointSummaries() { return engine!.checkpoints.map(({ nodes, ...checkpoint }) => ({ ...checkpoint, nodeCount: Object.keys(nodes).length })); }
window.flightdeckCanvas = api;
