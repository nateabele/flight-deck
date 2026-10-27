import { createBundledKitReader, captureKitResources } from './kit/resources.ts';
import { CanvasEngine } from './engine/commit.ts';
import { createDocument } from './engine/model.ts';
import { createCanvasHost } from './host/bridge.ts';
import type { NativeTransport } from './host/bridge.ts';
import type { EngineLease, Command } from './engine/protocol.ts';

declare global { interface Window { flightdeckCanvas: typeof api; } }
const native = window as unknown as { webkit: { messageHandlers: { canvas: { postMessage(value: string): Promise<string>; }; }; }; };
let engine: CanvasEngine | undefined;
let busy = false;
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
  const task = pending.get(event.data.request);
  if (task) { clearTimeout(task.timer); pending.delete(event.data.request); task.resolve(event.data.result); }
});
// Custom-scheme origins serialize differently across WebKit versions. The sandbox is
// opaque; bind the channel to this exact frame and a per-mount nonce, never native authority.
frame.addEventListener('load', () => frame.contentWindow!.postMessage({ channel: 'canvas-preview-1', kind: 'connect', nonce }, '*'));
frame.src = 'preview.html';
async function render() {
  await loaded;
  const id = ++request;
  const result = await new Promise<unknown>(resolve => {
    const timer = setTimeout(() => { pending.delete(id); resolve({ error: 'render_timeout' }); }, 5000);
    pending.set(id, { resolve, timer });
    frame.contentWindow!.postMessage({ channel: 'canvas-preview-1', kind: 'render', nonce, request: id, state: engine!.state }, '*');
  });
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
  inspect() { if (!engine) throw new Error("engine_not_ready"); return JSON.stringify({ state: engine.state, lastSeq: engine.lastSeq }); },
  async boot(input: { canvasId: string; documentId: string; sessionId: string; lease: EngineLease; }) {
    if (engine || busy) throw new Error('engine already booted');
    busy = true;
    try {
      const host = createCanvasHost(input.canvasId, input.lease, transport);
      readKit = createBundledKitReader(input.canvasId, input.lease, transport);
      // Initial document and every replay rule live in TS. Swift supplies only registered IDs.
      engine = await CanvasEngine.open(host, input.canvasId, { lease: input.lease, initial: createDocument(input.documentId), sessionId: input.sessionId });
      const rendered = await render();
      return JSON.stringify({ validated: true, seq: engine.lastSeq, revision: engine.state.revision, rendered });
    } finally { busy = false; }
  },
  async apply(json: string) {
    if (!engine || busy) throw Object.assign(new Error('Retry after ready'), { code: 'engine_not_ready' });
    busy = true;
    try {
      const command = JSON.parse(json) as Command;
      const ack = await engine.submit(command);
      // Rendering follows durable acceptance. A renderer refusal retains its last-good DOM.
      const rendered = await render();
      return JSON.stringify({ ...ack, revision: engine.state.revision, rendered });
    } catch (error) {
      const refusal = error as { code?: string; message?: string; };
      status.textContent = `Refused: ${refusal.message ?? String(error)}`;
      return JSON.stringify({ refusal: { code: refusal.code ?? 'invalid_command', message: refusal.message ?? String(error) } });
    } finally { busy = false; }
  },
};
window.flightdeckCanvas = api;
