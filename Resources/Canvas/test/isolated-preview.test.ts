import test from 'node:test';
import assert from 'node:assert/strict';
import { parseAdapterManifest } from '../src/project/adapter-manifest.ts';
import { IsolatedWebAdapter } from '../src/project/isolated.ts';
import { IsolatedPreview } from '../src/project/isolated-preview.ts';
import type { ElementSelection } from '../src/history/preview.ts';
import { FakeNativeAdapter } from './fixtures/native-adapter.ts';
import { pageFixture } from './fixtures/page.ts';

// The shell sends the same preview messages whichever renderer is active; these are the isolated translations.
async function rig(stateCapture = true) {
  const native = new FakeNativeAdapter(), committed = pageFixture(), picked: ElementSelection[] = [];
  const adapter = new IsolatedWebAdapter(native, parseAdapterManifest(new TextEncoder().encode(JSON.stringify({ schemaVersion: 1, name: 'Orders', capabilities: { stateCapture } }))), 'bundle', { hash: '0'.repeat(64), files: [] }, () => committed);
  await adapter.mount();
  const preview = new IsolatedPreview(adapter, s => picked.push(s), (() => 0) as never);
  return { native, adapter, preview, committed, picked };
}
test('revision and render-updates apply committed states in order through the adapter', async () => {
  const { preview, native, committed } = await rig();
  assert.deepEqual(await preview.call({ kind: 'revision' }), { revision: null });
  const second = { ...committed, revision: 'r2' };
  assert.deepEqual(await preview.call({ kind: 'render-updates', updates: [{ state: committed, presentation: null }, { state: second, presentation: null }] }), { deferred: false, resets: [], revision: 'r2' });
  assert.equal(native.page!.revision, 'r2');
  assert.deepEqual(await preview.call({ kind: 'revision' }), { revision: 'r2' });
});
test('capture and restore use the adapter only when it declares state capture; restore preview reports no discards', async () => {
  const on = await rig(true); await on.preview.call({ kind: 'render', state: on.committed });
  assert.deepEqual(await on.preview.call({ kind: 'capture', revision: on.committed.revision, scopeId: 'page' }), { schemaVersion: 1, revision: on.committed.revision, controls: [] });
  assert.deepEqual(await on.preview.call({ kind: 'restore-preview' }), []);
  const off = await rig(false); await off.preview.call({ kind: 'render', state: off.committed });
  assert.match(String((await off.preview.call({ kind: 'capture', revision: off.committed.revision, scopeId: 'page' }) as { error: string }).error), /does not capture/);
  assert.deepEqual(await off.preview.call({ kind: 'restore-state', scopeId: 'page', snapshots: [{ schemaVersion: 1, revision: 'x', controls: [] }] }), { resets: [], revision: off.committed.revision });
});
test('picking hands the shell a selection at the revision the adapter actually rendered', async () => {
  const { preview, native, committed, picked } = await rig();
  await preview.call({ kind: 'render', state: committed });
  assert.deepEqual(await preview.call({ kind: 'selection-mode', enabled: true }), { enabled: true }); assert.equal(native.pickMode, true);
  await preview.pollOnce(); assert.deepEqual(picked, [], 'nothing picked yet');
  native.picks = { nodeId: 'search', bounds: { x: 4, y: 5, width: 60, height: 20 } };
  await preview.pollOnce();
  assert.deepEqual(picked, [{ kind: 'selection.changed', nodeId: 'search', subjectRevision: committed.revision, bounds: { x: 4, y: 5, width: 60, height: 20 } }]);
  await preview.call({ kind: 'selection-mode', enabled: false }); assert.equal(native.pickMode, false);
});
test('highlight returns the element geometry for Show anchor, and null for an element the adapter does not render', async () => {
  const { preview, committed } = await rig();
  await preview.call({ kind: 'render', state: committed });
  assert.deepEqual(await preview.call({ kind: 'highlight', nodeId: 'search' }), { kind: 'selection.changed', nodeId: 'search', subjectRevision: committed.revision, bounds: { x: 10, y: 20, width: 100, height: 30 } });
  assert.equal(await preview.call({ kind: 'highlight', nodeId: 'absent' }), null);
  assert.equal(await preview.call({ kind: 'highlight', nodeId: null }), null);
});
test('history comparison is unsupported, and an adapter failure is reported without throwing', async () => {
  const { preview, native, committed } = await rig();
  assert.match(String((await preview.call({ kind: 'comparison' }) as { error: string }).error), /adapter_unsupported/);
  native.tamper = () => 'not json';
  assert.match(String((await preview.call({ kind: 'render', state: committed }) as { error: string }).error), /did not return JSON/);
});
