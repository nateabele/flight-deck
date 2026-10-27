import { DOMRenderer } from './dom.ts';
import type { RestorePresentation } from './dom.ts';
import type { DocumentState } from '../engine/protocol.ts';
const renderer = new DOMRenderer(document.querySelector('main')!);
let pendingUpdates: { state: DocumentState; presentation: RestorePresentation | null }[] = [];
function drainUpdates() {
  let error: string | undefined;
  const resets = [];
  while (pendingUpdates.length) {
    const update = pendingUpdates[0];
    if (renderer.appliedRevision === update.state.revision) { pendingUpdates.shift(); continue; }
    try {
      const result = renderer.apply(update.state, update.presentation);
      if (result.deferred) return { ...result, revision: renderer.appliedRevision };
      resets.push(...result.resets); error = undefined;
    } catch (caught) { error = String(caught); }
    pendingUpdates.shift();
  }
  return { deferred: false, resets, revision: renderer.appliedRevision, ...(error ? { error } : {}) };
}
// The renderer applies its deferred first transition at compositionend. Drain the
// remaining committed transitions afterwards, skipping any already-applied capture.
document.addEventListener('compositionend', () => queueMicrotask(drainUpdates), true);
const origin = location.protocol === 'canvas:' ? 'canvas://app' : location.origin;
let nonce: string | undefined;
window.addEventListener('message', event => {
  if (event.source !== parent || (event.origin !== origin && !(location.protocol === 'canvas:' && event.origin === 'null')) || event.data?.channel !== 'canvas-preview-1') return;
  if (event.data.kind === 'connect' && typeof event.data.nonce === 'string' && event.data.nonce.length <= 128) {
    nonce = event.data.nonce;
    parent.postMessage({ channel: 'canvas-preview-1', kind: 'loaded', nonce }, '*'); return;
  }
  if (!['render', 'capture', 'restore-preview', 'restore-state', 'revision', 'render-updates'].includes(event.data.kind) || !nonce || event.data.nonce !== nonce) return;
  let result: unknown;
  try {
    if (event.data.kind === 'revision') result = { revision: renderer.appliedRevision };
    else if (event.data.kind === 'render-updates') {
      const updates: typeof pendingUpdates = event.data.updates;
      // IME completion can drain the old queue after the shell reads our revision.
      // Drop the entire applied prefix at receipt, so ordinary resets and captures
      // cannot replay over input entered between that reply and this message.
      const applied = updates.findIndex(update => update.state.revision === renderer.appliedRevision);
      pendingUpdates = updates.slice(applied + 1);
      result = drainUpdates();
    }
    else if (event.data.kind === 'restore-state') {
      for (const snapshot of event.data.snapshots) renderer.restoreState(snapshot, event.data.scopeId);
      result = { resets: [...renderer.resets], revision: renderer.appliedRevision };
    } else result = event.data.kind === 'capture' ? renderer.captureState(event.data.revision, event.data.scopeId)
    : event.data.kind === 'restore-preview' ? renderer.previewRestore(event.data.revision, event.data.state, event.data.scopeId, event.data.interaction)
      : { ...renderer.apply(event.data.state, event.data.presentation), revision: renderer.appliedRevision }; }
  catch (error) { result = { error: String(error) }; }
  parent.postMessage({ channel: 'canvas-preview-1', nonce, request: event.data.request, result }, '*');
});
