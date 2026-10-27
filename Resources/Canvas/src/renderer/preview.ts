import { DOMRenderer } from './dom.ts';
const renderer = new DOMRenderer(document.querySelector('main')!);
const origin = location.protocol === 'canvas:' ? 'canvas://app' : location.origin;
let nonce: string | undefined;
window.addEventListener('message', event => {
  if (event.source !== parent || (event.origin !== origin && !(location.protocol === 'canvas:' && event.origin === 'null')) || event.data?.channel !== 'canvas-preview-1') return;
  if (event.data.kind === 'connect' && typeof event.data.nonce === 'string' && event.data.nonce.length <= 128) {
    nonce = event.data.nonce;
    parent.postMessage({ channel: 'canvas-preview-1', kind: 'loaded', nonce }, '*'); return;
  }
  if (!['render', 'capture', 'restore-preview', 'restore-state'].includes(event.data.kind) || !nonce || event.data.nonce !== nonce) return;
  let result: unknown;
  try {
    if (event.data.kind === 'restore-state') {
      for (const snapshot of event.data.snapshots) renderer.restoreState(snapshot, event.data.scopeId);
      result = { resets: [...renderer.resets], revision: renderer.appliedRevision };
    } else result = event.data.kind === 'capture' ? renderer.captureState(event.data.revision, event.data.scopeId)
    : event.data.kind === 'restore-preview' ? renderer.previewRestore(event.data.revision, event.data.state, event.data.scopeId, event.data.interaction)
      : { ...renderer.apply(event.data.state, event.data.presentation), revision: renderer.appliedRevision }; }
  catch (error) { result = { error: String(error) }; }
  parent.postMessage({ channel: 'canvas-preview-1', nonce, request: event.data.request, result }, '*');
});
