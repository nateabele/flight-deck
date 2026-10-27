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
  if (event.data.kind !== 'render' || !nonce || event.data.nonce !== nonce) return;
  let result: unknown;
  try { result = { ...renderer.apply(event.data.state), revision: event.data.state.revision }; }
  catch (error) { result = { error: String(error) }; }
  parent.postMessage({ channel: 'canvas-preview-1', nonce, request: event.data.request, result }, '*');
});
