import { AnnotationPanel } from './annotations/panel.ts';
import { contextBytes } from './engine/feedback.ts';
import { deliverySchema } from './engine/protocol.ts';
import type { EngineCommand } from './engine/protocol.ts';
import { HistoryPanel } from './history/panel.ts';
import { selectionSchema, appliedRevisionSchema } from './history/preview.ts';
import { createBundledKitReader, captureKitResources } from './kit/resources.ts';
import { CanvasEngine } from './engine/commit.ts';
import { createDocument } from './engine/model.ts';
import { createCanvasHost, createProjectReader } from './host/bridge.ts';
import { ProjectService, isProjectKind } from './project/service.ts';
import { importLegacyHtml } from './project/legacy-import.ts';
import type { IsolatedHost } from './project/service.ts';
import { IsolatedWebAdapter } from './project/isolated.ts';
import type { NativeAdapterApi } from './project/isolated.ts';
import { IsolatedPreview } from './project/isolated-preview.ts';
import type { NativeTransport } from './host/bridge.ts';
import { engineQuerySchema, interactionSnapshotSchema } from './engine/protocol.ts';
import type { EngineLease } from './engine/protocol.ts';
import { createRenderPlan } from './renderer/plan.ts';
import { PlayMode } from './play-mode.ts';
import playerJs from 'virtual:player-js';
import { StreamRegistry, engineBind, wireString } from './stream/producer.ts';
import type { RestorePreview } from './engine/restore.ts';
import { currentScopeHash } from './engine/restore.ts';

declare global { interface Window { flightdeckCanvas: typeof api; } }
const native = window as unknown as { webkit: { messageHandlers: { canvas: { postMessage(value: string): Promise<string>; }; }; }; };
let engine: CanvasEngine | undefined;
let busy = false;
let sending = false;
let submittedRenderRevision: string | null = null;
let renderedRevision: string | null = null;
let historyPanel: HistoryPanel | undefined;
let annotationPanel: AnnotationPanel | undefined;
let readKit: ReturnType<typeof createBundledKitReader> | undefined;
let project: ProjectService | undefined;
let isolatedPreview: IsolatedPreview | undefined;
const frame = document.querySelector('iframe')!;
const status = document.querySelector('#status')!;
let frameReady: () => void;
const loaded = new Promise<void>(resolve => { frameReady = resolve; });
const nonce = Array.from(crypto.getRandomValues(new Uint32Array(4)), n => n.toString(16)).join('-');
let request = 0;
const pending = new Map<number, { resolve: (value: unknown) => void; timer: ReturnType<typeof setTimeout>; }>();
window.addEventListener('message', event => {
  if (event.source !== frame.contentWindow || event.origin !== 'null' || event.data?.channel !== 'canvas-preview-1' || event.data.nonce !== nonce) return;
  if (event.data.kind === 'preview.applied') {
    const { channel: _, nonce: __, ...payload } = event.data;
    const applied = appliedRevisionSchema.safeParse(payload); if (applied.success) renderedRevision = applied.data.revision;
    return;
  }
  if (event.data.kind === 'selection.cleared') { annotationPanel?.clearGeometry(); return; }
  if (event.data.kind === 'loaded') { frameReady(); return; }
  if (event.data.kind === 'selection.geometry') {
    const { channel: _, nonce: __, ...payload } = event.data;
    const selection = selectionSchema.safeParse({ ...payload, kind: 'selection.changed' });
    if (selection.success) annotationPanel?.geometry(selection.data); return;
  }
  if (event.data.kind === 'selection.changed') {
    const { channel: _, nonce: __, ...payload } = event.data; const selection = selectionSchema.safeParse(payload);
    if (selection.success) { historyPanel?.selection(selection.data); annotationPanel?.selection(selection.data); } return;
  }
  const task = pending.get(event.data.request);
  if (task) { clearTimeout(task.timer); pending.delete(event.data.request); task.resolve(event.data.result); }
});
// Custom-scheme origins serialize differently across WebKit versions. The sandbox is
// opaque; bind the channel to this exact frame and a per-mount nonce, never native authority.
frame.addEventListener('load', () => frame.contentWindow!.postMessage({ channel: 'canvas-preview-1', kind: 'connect', nonce }, '*'));
frame.src = 'preview.html';
// Play mode is a view of the preview. Its controller holds the preview channel and nothing else: it cannot submit to the engine.
const playButton = document.querySelector<HTMLButtonElement>('#play')!;
const playMode = new PlayMode(message => previewCall(message), enabled => {
  // Entering Play drops any open history comparison (the preview has already ended it), so no Apply is left pointing at a comparison nobody sees.
  if (enabled) historyPanel?.markComparisonEnded();
  document.body.toggleAttribute('data-play', enabled); playButton.setAttribute('aria-pressed', String(enabled)); });
playButton.addEventListener('click', () => {
  if (isolatedPreview) { status.textContent = 'Play is not available while a project adapter is shown.'; return; }
  void playMode.toggle().catch(error => { status.textContent = `Play refused: ${error instanceof Error ? error.message : String(error)}`; });
});
async function previewCall(message: Record<string, unknown>) {
  // While an isolated project adapter is selected, the preview is its separate view, not this frame.
  if (isolatedPreview) {
    const result = await isolatedPreview.call(message);
    // What the adapter confirmed it rendered, validated like any reply, is the revision the user is looking at.
    if (['render', 'render-updates', 'revision'].includes(String(message.kind)) && !(result as { error?: string })?.error && typeof (result as { revision?: unknown })?.revision === 'string') renderedRevision = (result as { revision: string }).revision;
    return result;
  }
  await loaded;
  const id = ++request;
  const result = await new Promise<unknown>(resolve => {
    const timer = setTimeout(() => { pending.delete(id); resolve({ error: 'preview_timeout' }); }, 5000);
    pending.set(id, { resolve, timer });
    frame.contentWindow!.postMessage({ ...message, channel: 'canvas-preview-1', nonce, request: id }, '*');
  });
  return result;
}
const selecting = new Set<string>();
function panelPreview(source: string) {
  return (message: Record<string, unknown>) => {
    if (message.kind === 'selection-mode') {
      if (message.enabled) selecting.add(source); else selecting.delete(source);
      return previewCall({ ...message, enabled: selecting.size > 0 });
    }
    return previewCall(message);
  };
}
async function render() {
  if (engine!.renderStatus.readOnly) {
    status.textContent = 'Read-only: ' + engine!.renderStatus.reasons.join('; ');
    return { readOnly: true, reasons: engine!.renderStatus.reasons };
  }
  let applied = await previewCall({ kind: 'revision' }) as { revision?: string | null };
  // A query the preview did not answer (a busy machine can stall it past the 5 s wait; the reply is then `{ error }`) says nothing about the revision it
  // shows. Ask once more. If it is still silent the applied revision is unknown, which is not the fresh-preview `null`: the committed presentation (a restore's
  // captured values) is delivered against a known revision exactly once. So this render is refused, the preview keeps what it has, and the next render retries.
  if (typeof applied.revision !== 'string' && applied.revision !== null) applied = await previewCall({ kind: 'revision' }) as { revision?: string | null };
  if (typeof applied.revision !== 'string' && applied.revision !== null) {
    const result = { error: 'preview_revision_unknown' };
    status.textContent = `Committed ${engine!.lastSeq} · Render refused: ${result.error} (previous preview retained)` + (project?.statusNote ? ` · ${project.statusNote}` : '');
    return result;
  }
  const updates = engine!.presentationUpdates(applied.revision);
  // Catch up committed transitions, not the retried command: an ack-lost restore may
  // be unseen, already rendered, or followed by newer edits. Captures apply only once.
  const result = updates.length ? await previewCall({ kind: 'render-updates', updates }) : { revision: applied.revision, unchanged: true };
  submittedRenderRevision = engine!.state.revision;
  const report = result as { error?: string; resets?: unknown[]; deferred?: boolean; revision?: string; };
  status.textContent = `Committed ${engine!.lastSeq} · ` + (report.error ? `Render refused: ${report.error} (previous preview retained)` : report.deferred ? 'Waiting for text composition' : report.resets?.length ? `${report.resets.length} interaction state reset(s)` : engine!.state.revision)
    + (project?.statusNote ? ` · ${project.statusNote}` : '');
  return result;
}
const transport: NativeTransport = async message => {
  const reply = await native.webkit.messageHandlers.canvas.postMessage(JSON.stringify(message));
  const value = JSON.parse(reply);
  if (value.error) throw Object.assign(new Error(value.message), { code: value.error });
  return value;
};
let regionObserver: ResizeObserver | undefined;
let stopWatching: (() => void) | undefined;
// Native owns the adapter's view, instance IDs and nonces. Replies are validated by IsolatedWebAdapter, never trusted here.
function adapterApi(canvasId: string, lease: EngineLease): NativeAdapterApi {
  const call = (method: string, payload: unknown) => transport({ transportVersion: 1, canvasId, lease: { ...lease }, method, payload }) as Promise<Record<string, unknown>>;
  return {
    async available() { try { return (await call('adapterInfo', null)).available === true; } catch { return false; } },
    async current() { const r = await call('adapterCurrent', null); return { instanceId: String(r.instanceId), nonce: String(r.nonce) }; },
    async mount(buildDir, bundle) { const r = await call('adapterMount', { buildDir, bundleHash: bundle.hash, files: bundle.files }); return { instanceId: String(r.instanceId), nonce: String(r.nonce) }; },
    async call(envelope) { const r = await call('adapterCall', envelope); if (typeof r !== 'string') throw new Error('adapter reply is not text'); return r; },
    async dispose() { await call('adapterDispose', null); },
    async region(rect) { await call('adapterRegion', rect); },
  };
}
const api = {
  async kitResourceStatus() {
    if (!readKit) throw new Error('engine_not_ready');
    const manifest = JSON.parse(new TextDecoder().decode(await readKit('kit-manifest.json')));
    const result = await captureKitResources(manifest, readKit);
    return JSON.stringify({ manifest: result.manifest, dependencyHash: result.dependencyHash, count: result.blobs.length });
  },
  /** Native calls this after it has marked the engine ready: only then does the host take the writes of a post-replay snapshot. */
  ready() { if (engine && !busy) void engine.sealAfterReady().catch(() => { }); return 'ready'; },
  inspect() { if (!engine) throw new Error("engine_not_ready"); return JSON.stringify({ state: engine.state, lastSeq: engine.lastSeq, checkpoints: engine.checkpointsPending ? engine.checkpoints : checkpointSummaries(), checkpointsPending: engine.checkpointsPending, history: engine.history, annotations: engine.annotations, feedback: engine.feedback, renderStatus: engine.renderStatus, recovery: engine.recoveryStatus, recoveryTimings: engine.recoveryTimings }); },
  async boot(input: { canvasId: string; documentId: string; sessionId: string; lease: EngineLease; }) {
    if (engine || busy) throw new Error('engine already booted');
    busy = true;
    try {
      const host = createCanvasHost(input.canvasId, input.lease, transport);
      readKit = createBundledKitReader(input.canvasId, input.lease, transport);
      const readProject = createProjectReader(input.canvasId, input.lease, transport);
      // Initial document and every replay rule live in TS. Swift supplies only registered IDs.
      engine = await CanvasEngine.open(host, input.canvasId, { lease: input.lease, initial: createDocument(input.documentId), sessionId: input.sessionId, resourceReader: readKit,
        captureInteraction: async (revision, scopeId) => {
          const result = await previewCall({ kind: 'capture', revision, scopeId });
          if ((result as { error?: string })?.error) throw new Error(String((result as { error: string }).error));
          return interactionSnapshotSchema.parse(result);
        }, // The adapter validates what it renders when it applies it; the kit's plan would refuse project component types.
        preflight: state => { if (!isolatedPreview) createRenderPlan(state); },
        previewInteraction: async (revision, state, scopeId, interaction) => {
          const result = await previewCall({ kind: 'restore-preview', revision, state, scopeId, interaction });
          if ((result as { error?: string })?.error) throw new Error(String((result as { error: string }).error));
          return result as RestorePreview['discardedState'];
        } });
      const nativeAdapter = adapterApi(input.canvasId, input.lease);
      const offered = await nativeAdapter.available();
      // Native code mounts a separate, unprivileged web view; the shell only drives it and never loads project code itself.
      const isolatedHost: IsolatedHost = { available: offered,
        async activate(buildDir, manifest, bundle) {
          const adapter = new IsolatedWebAdapter(nativeAdapter, manifest, buildDir, bundle, () => engine!.state);
          // A mount native code refused (for example while the user has not allowed it yet) holds nothing: tearing down would also drop the open consent prompt.
          try { await adapter.mount(); await adapter.apply(engine!.state); } catch (error) { if (adapter.mounted) await nativeAdapter.dispose().catch(() => {}); throw error; }
          isolatedPreview?.stop(); stopWatching?.();
          isolatedPreview = new IsolatedPreview(adapter, selection => { historyPanel?.selection(selection); annotationPanel?.selection(selection); annotationPanel?.geometry(selection); });
          renderedRevision = adapter.appliedRevision;
          frame.style.visibility = 'hidden';
          const place = () => { const r = frame.getBoundingClientRect(); void nativeAdapter.region({ x: r.x, y: r.y, width: r.width, height: r.height }).catch(() => {}); };
          regionObserver?.disconnect(); regionObserver = new ResizeObserver(place); regionObserver.observe(frame); window.addEventListener('resize', place); place();
          // A replaced web process comes back to the committed screen by itself: native code mounts the new
          // instance of the pinned build, and this brings it to the committed revision with no new command.
          adapter.onRecovery = (state, detail) => {
            if (state === 'recovering') status.textContent = 'Project adapter restarted. Restoring the committed screen…';
            else if (state === 'failed') status.textContent = `Project adapter unavailable: ${detail ?? 'recovery failed'}`;
            else { renderedRevision = adapter.appliedRevision; status.textContent = `Committed ${engine!.lastSeq} · ${project?.statusNote ?? ''}`; }
          };
          const timer = setInterval(() => { if (!busy) void adapter.reconnect().catch(() => {}); }, 1000);
          stopWatching = () => clearInterval(timer);
        },
        async deactivate() {
          const preview = isolatedPreview; isolatedPreview = undefined; preview?.stop(); stopWatching?.(); stopWatching = undefined;
          regionObserver?.disconnect(); regionObserver = undefined; frame.style.visibility = '';
          await nativeAdapter.dispose().catch(() => {});
          await render().catch(() => {});
        } };
      project = new ProjectService({ reader: readProject, engine, host, canvasId: input.canvasId, actorId: 'producer', scopeId: () => engine!.head.rootId, isolated: isolatedHost });
      const rendered = await render();
      historyPanel = new HistoryPanel(document.querySelector('#history')!, scope => ({ state: engine!.state, scopes: engine!.historyScopes, view: engine!.historyViewPartial(scope || engine!.state.rootId) }),
        async command => JSON.parse(await api.apply(JSON.stringify(command))), panelPreview('history'));
      // Recovery from a sealed snapshot leaves old checkpoints to verify after ready; the panel draws what it can and redraws when they are done.
      void engine!.verified().then(() => historyPanel?.refresh(), () => historyPanel?.refresh());
      annotationPanel = new AnnotationPanel(document.querySelector('#annotations')!, engine, frame,
        async command => { const result = JSON.parse(await applyInternal(JSON.stringify(command))); if (result.refusal) throw new Error(result.refusal.message); }, panelPreview('comments'),
        async (action, selection) => {
          if (busy || sending) throw new Error('Wait for the current commit, then send again.');
          if (action === 'revise-selection' && !selection) throw new Error('Select an element first.');
          // Freeze synchronously at the trusted click, before any native await or producer edit.
          if (!renderedRevision) throw new Error('Wait for the preview to render before sending.');
          sending = true;
          try {
            const frozen = engine!.freezeFeedback(selection?.subjectRevision ?? renderedRevision, selection ? { nodeId: selection.nodeId, subjectRevision: selection.subjectRevision } : null, action);
            const messageId = crypto.randomUUID();
            const descriptor = { messageId, destinationSessionId: input.sessionId, action, contextHash: frozen.contextHash };
            await host.putBlob(input.canvasId, contextBytes(frozen.context));
            const approval = await transport({ transportVersion: 1, canvasId: input.canvasId, lease: input.lease, method: 'deliveryIntent', payload: descriptor }) as { descriptor: unknown; intent: string };
            const command: EngineCommand = { kind: 'feedback.send', eventId: messageId, actorId: 'canvas-user', descriptor: deliverySchema.parse(approval.descriptor), context: frozen.context };
            const result = JSON.parse(await applyInternal(JSON.stringify(command), approval.intent));
            if (result.refusal) throw new Error(result.refusal.message);
          } finally { sending = false; }
        }, id => host.deliveryStatus(input.canvasId, id));
      if (!engine.renderStatus.readOnly && engine.recoveredInteractions.length) {
        const recovered = await previewCall({ kind: 'restore-state', scopeId: engine.state.rootId, snapshots: engine.recoveredInteractions });
        if ((recovered as { error?: string })?.error) throw new Error(String((recovered as { error: string }).error));
      }
      return JSON.stringify({ validated: true, seq: engine.lastSeq, revision: engine.state.revision, rendered });
    } finally { busy = false; }
  },
  async apply(json: string) { return applyInternal(json); },
  async stream(json: string) { return streamInternal(json); },
};
async function applyInternal(json: string, deliveryIntent?: string) {
    if (!engine || busy) throw Object.assign(new Error('Retry after ready'), { code: 'engine_not_ready' });
    busy = true;
    try {
      const command = JSON.parse(json);
      if (command?.kind === 'html.import') {
        const { importId, html, title } = command;
        const result = await importLegacyHtml({ submit: next => commitAndRender(next as { kind?: string }), head: () => engine!.head, committed: id => engine!.committedEvent(id), committedWithPrefix: prefix => engine!.committedEventsWithPrefix(prefix) }, { importId, html, title, actorId: 'legacy-import' });
        return JSON.stringify(result);
      }
      if (isProjectKind(command?.kind)) {
        const result = await project!.handle(command);
        if (command.kind === 'project.adapter') status.textContent = project!.statusNote ?? 'Built-in kit';
        return JSON.stringify(result);
      }
      const query = engineQuerySchema.safeParse(command);
      if (query.success && query.data.kind === 'annotation.list') return JSON.stringify({ annotations: engine.annotations, lastSeq: engine.lastSeq });
      if (query.success && query.data.kind === 'feedback.list') return JSON.stringify({ feedback: engine.feedback, lastSeq: engine.lastSeq });
      if (query.success && (query.data.kind === 'history.list' || query.data.kind === 'checkpoint.list')) await engine.verified();
      if (query.success && query.data.kind === 'history.list') return JSON.stringify({ ...engine.historyView(query.data.scopeId), lastSeq: engine.lastSeq });
      if (query.success && query.data.kind === 'history.preview') {
        const plan = await engine.previewHistory(query.data.request);
        return JSON.stringify({ plan, comparison: engine.historyComparison(plan.planHash), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      }
      if (query.success && query.data.kind === 'render.static') return JSON.stringify({ ...engine.staticPage(query.data.screen, query.data.viewport), lastSeq: engine.lastSeq });
      if (query.success && query.data.kind === 'checkpoint.export') return JSON.stringify({ ...await engine.exportCheckpoint(query.data.checkpointId, query.data.player ? { player: { js: playerJs } } : undefined), lastSeq: engine.lastSeq });
      if (query.success && query.data.kind === 'checkpoint.list') return JSON.stringify({ checkpoints: checkpointSummaries(), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      if (query.success && query.data.kind === 'checkpoint.inspect') {
        return JSON.stringify({ ...await engine.inspectCheckpoint(query.data.checkpointId), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      }
      if (query.success && query.data.kind === 'restore.preview') {
        const plan = await engine.previewRestore(query.data.request);
        return JSON.stringify({ plan, revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      }
      if (query.success && query.data.kind === 'scope.inspect') return JSON.stringify({ scopeId: query.data.scopeId, scopeHash: currentScopeHash(engine.state, query.data.scopeId), revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq });
      return JSON.stringify(await commitAndRender(command, deliveryIntent));
    } catch (error) {
      const refusal = error as { code?: string; message?: string; };
      status.textContent = `Refused: ${refusal.message ?? String(error)}`;
      return JSON.stringify({ refusal: { code: refusal.code ?? 'invalid_command', message: refusal.message ?? String(error) } });
    } finally { busy = false; }
}
// Durable commit first; rendering follows it. Shared by `apply` and each streamed record.
async function commitAndRender(command: { kind?: string }, deliveryIntent?: string) {
  const ack = await engine!.submit(command as EngineCommand, deliveryIntent);
  // A renderer refusal retains its last-good DOM.
  const rendered = !(command.kind?.startsWith('annotation.') || command.kind === 'feedback.send') || engine!.state.revision !== submittedRenderRevision ? await render() : { metadataOnly: true };
  if (rendered && typeof rendered === 'object' && 'metadataOnly' in rendered) status.textContent = `Committed ${engine!.lastSeq} · feedback saved`;
  historyPanel?.refresh();
  annotationPanel?.refresh();
  return { ...ack, revision: engine!.state.revision, branchId: engine!.state.branchId, rendered };
}
// Each record is committed durably and rendered before the next is read; the registry owns framing.
const streams = new StreamRegistry(() => ({
  head: () => engine!.head,
  committed: id => engine!.committedEvent(id),
  bind: (eventId, intentHash) => engineBind(engine!)(eventId, intentHash),

  async commit(command) {
    const result = await commitAndRender(command as { kind?: string });
    const rendered = result.rendered as { error?: string; deferred?: boolean; resets?: unknown[] } | undefined;
    return { firstSeq: result.firstSeq, lastSeq: result.lastSeq, duplicate: result.duplicate, revision: result.revision,
      rendered: { ...(rendered?.error ? { error: rendered.error } : {}), ...(rendered?.deferred ? { deferred: true } : {}), resets: rendered?.resets?.length ?? 0 } };
  },
}));
async function streamInternal(json: string) {
  if (!engine || busy) throw Object.assign(new Error('Retry after ready'), { code: 'engine_not_ready' });
  busy = true;
  try { return wireString(await streams.handle(JSON.parse(json)), { revision: engine.state.revision, branchId: engine.state.branchId, lastSeq: engine.lastSeq }); }
  catch (error) {
    const refusal = error as { code?: string; message?: string; };
    return JSON.stringify({ refusal: { code: refusal.code ?? 'stream_refused', message: refusal.message ?? String(error) } });
  } finally { busy = false; }
}
function checkpointSummaries() { return engine!.checkpointSummaries(); }
window.flightdeckCanvas = api;
