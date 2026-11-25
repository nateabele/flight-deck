import { ElementChannel } from '../history/preview.ts';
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
document.addEventListener('compositionend', () => queueMicrotask(() => { drainUpdates(); elements.refresh(); publishRevision(); }), true);
const origin = location.protocol === 'canvas:' ? 'canvas://app' : location.origin;
let nonce: string | undefined;
function publishRevision() { parent.postMessage({ channel: 'canvas-preview-1', nonce, kind: 'preview.applied', revision: renderer.appliedRevision }, '*'); }
const elements = new ElementChannel(renderer, (selection, picked) => parent.postMessage({ ...selection, kind: selection ? (picked ? 'selection.changed' : 'selection.geometry') : 'selection.cleared', channel: 'canvas-preview-1', nonce }, '*'));
let wantsSelection = false;
const comparison = document.createElement('section'); comparison.id = 'history-comparison'; document.body.append(comparison);
function endComparison() { comparison.replaceChildren(); renderer.container.hidden = false; elements.paint(); }
function compare(before: DocumentState, after: DocumentState, scopeId: string) {
  endComparison();
  for (const [label, state] of [['Before', before], ['After', after]] as const) {
    const section = document.createElement('section'), title = document.createElement('h2'), content = document.createElement('div');
    title.textContent = label; content.inert = true; section.append(title, content); comparison.append(section);
    const comparisonRenderer = new DOMRenderer(content); comparisonRenderer.apply(state);
    const selected = comparisonRenderer.resolveElement(scopeId); if (selected) selected.style.outline = '2px solid #007aff';
  }
  renderer.container.hidden = true; elements.paint();
}
window.addEventListener('message', event => {
  if (event.source !== parent || (event.origin !== origin && !(location.protocol === 'canvas:' && event.origin === 'null')) || event.data?.channel !== 'canvas-preview-1') return;
  if (event.data.kind === 'connect' && typeof event.data.nonce === 'string' && event.data.nonce.length <= 128) {
    nonce = event.data.nonce;
    elements.paint();
    parent.postMessage({ channel: 'canvas-preview-1', kind: 'loaded', nonce }, '*'); return;
  }
  if (!['play', 'render', 'capture', 'restore-preview', 'restore-state', 'revision', 'render-updates', 'selection-mode', 'highlight', 'comparison', 'comparison-end'].includes(event.data.kind) || !nonce || event.data.nonce !== nonce) return;
  let result: unknown;
  try {
    // Play shows the live canvas: a comparison that answers after Play was entered is not drawn (the panel is told, and drops its plan).
    if (event.data.kind === 'comparison' && renderer.playing) result = { ignored: 'playing', revision: renderer.appliedRevision };
    else if (event.data.kind === 'comparison') { compare(event.data.before, event.data.after, event.data.scopeId); result = { comparisonRevision: event.data.after.revision, revision: renderer.appliedRevision }; }
    else if (event.data.kind === 'comparison-end') { endComparison(); result = { revision: renderer.appliedRevision }; }
    else if (event.data.kind === 'selection-mode') { wantsSelection = event.data.enabled === true; elements.selecting = wantsSelection && !renderer.playing; result = { enabled: elements.selecting }; }
    // Play mode is a view of the preview alone. While it is on, clicks play the comp instead of picking elements for comments.
    else if (event.data.kind === 'play') {
      // An open comparison hides the live canvas: end it first. The live DOM keeps its local control values.
      if (event.data.enabled === true) { endComparison(); renderer.play(); } else renderer.stop();
      elements.selecting = wantsSelection && !renderer.playing;
      result = { playing: renderer.playing, screen: renderer.currentScreen ?? null, revision: renderer.appliedRevision };
    }
    else if (event.data.kind === 'highlight') result = elements.highlight(typeof event.data.nodeId === 'string' ? event.data.nodeId : null);
    else if (event.data.kind === 'revision') result = { revision: renderer.appliedRevision };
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
  elements.refresh(); publishRevision();
  parent.postMessage({ channel: 'canvas-preview-1', nonce, request: event.data.request, result }, '*');
});
