import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { CanvasEngine } from '../src/engine/commit.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { hashScope } from '../src/engine/hash.ts';
import { hashJson } from '../src/engine/hash.ts';
import { captureDependencies, emptyDependencies } from '../src/engine/dependencies.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';
import type { Operation } from '../src/engine/protocol.ts';

async function fixture(initial = pageFixture()) {
  const host = new MemoryCanvasHost();
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', preflight: state => { createRenderPlan(state); } });
  const checkpoint = async (scopeId = 'sidebar') => engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId, expectedRevision: engine.state.revision, label: 'C', parentCheckpointId: null, capture: null });
  const edit = async (operations: Operation[]) => engine.submit({ eventId: 'edit-' + engine.lastSeq, actorId: 'a', transactionId: 'tx', scopeId: 'page', branchId: 'main', baseRevision: engine.state.revision, operations });
  const request = () => ({ eventId: 'restore', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'sidebar'), statePolicy: 'preserve-compatible' as const, insertion: null });
  return { engine, host, checkpoint, edit, request };
}
for (const direction of ['outgoing', 'incoming'] as const) for (const prop of ['nodeRefs', 'forId'] as const) {
  test(`R2 ${direction} ${prop} refuses dangling references before writes/publication`, async () => {
    const initial = pageFixture(); initial.nodes.main = { id: 'main', type: 'TextField', props: {}, children: [] };
    if (direction === 'outgoing') {
      initial.nodes.sidebar.children.push('label');
      initial.nodes.label = { id: 'label', type: 'Label', props: prop === 'forId' ? { text: 'Label', forId: 'main' } : { text: 'Label', nodeRefs: ['main'] }, children: [] };
    }
    const { engine, host, checkpoint, edit, request } = await fixture(initial);
    await checkpoint();
    if (direction === 'outgoing') await edit([{ op: 'remove', nodeId: 'main' }]);
    else await edit([
      { op: 'insert', parentId: 'sidebar', beforeId: null, node: { id: 'extra', type: 'TextField', props: {}, children: [] } },
      { op: 'insert', parentId: 'page', beforeId: null, node: { id: 'outside-label', type: 'Label', props: prop === 'forId' ? { text: 'Outside', forId: 'extra' } : { text: 'Outside', nodeRefs: ['extra'] }, children: [] } },
    ]);
    const before = { state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size };
    const r = request(), plan = await engine.previewRestore(r);
    assert.ok(plan.conflicts.some(c => c.code === 'dependency' && c.explanation.includes(direction === 'outgoing' ? 'main' : 'extra')));
    await assert.rejects(engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash }));
    assert.deepEqual({ state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size }, before);
  });
}
for (const scope of ['sidebar', 'page']) for (const isolated of [false, true]) {
  test(`R3 accent ${scope} ${isolated ? 'explicit root isolation' : 'outside change conflict'}`, async () => {
    const initial = pageFixture(); initial.nodes.page.props.accent = '#ff0000';
    if (isolated) initial.nodes.sidebar.props.accent = '#123456';
    const { engine, host, checkpoint, edit, request } = await fixture(initial);
    await checkpoint(scope);
    await edit([{ op: 'setProps', nodeId: 'page', set: { accent: '#00ff00' }, unset: [] }]);
    const before = { state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size };
    const r = request(), plan = await engine.previewRestore(r);
    if (isolated) {
      assert.deepEqual(plan.conflicts, []); await engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash });
      assert.equal(createRenderPlan(engine.state).nodes.get('sidebar')!.props.styles['--kit-accent'], '#123456');
      assert.equal(engine.state.nodes.page.props.accent, '#00ff00');
    } else {
      assert.ok(plan.conflicts.some(c => c.code === 'dependency' && c.explanation.includes('accent')));
      await assert.rejects(engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash }));
      assert.deepEqual({ state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size }, before);
    }
  });
}
test('pre-review committed journal and snapshot retain their original hashes and restore provenance', async () => {
  const data = JSON.parse(await readFile(new URL('./fixtures/checkpoint-pre-review.json', import.meta.url), 'utf8'));
  for (const snapshot of [true, false]) {
    const host = new MemoryCanvasHost(); host.bundle = structuredClone(data.bundle);
    if (!snapshot) host.bundle.snapshot = null;
    for (const blob of data.blobs) host.blobs.set(blob.hash, new Uint8Array(Buffer.from(blob.base64, 'base64')));
    const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: data.initial, sessionId: 'session-a' });
    assert.deepEqual(engine.state, data.state); assert.equal(engine.history.at(-1)?.sourceCheckpointId, 'old');
  }
});
test('recorded v1 duplicate reference edges retain their original dependency hash', async () => {
  const data = JSON.parse(await readFile(new URL('./fixtures/checkpoint-pre-review.json', import.meta.url), 'utf8'));
  const address = data.bundle.events[0].body.payload.dependencyBlobHash;
  const bytes = data.blobs.find((b: { hash: string }) => b.hash === address);
  const expected = JSON.parse(Buffer.from(bytes.base64, 'base64').toString('utf8'));
  expected.nodeReferences = [{ from: 'sidebar', to: 'main' }, { from: 'sidebar', to: 'main' }];
  data.initial.nodes.sidebar.props.nodeRefs = ['main', 'main'];
  const actual = captureDependencies(data.initial, 'sidebar', emptyDependencies(), false, undefined, 1);
  assert.equal(hashJson(actual), hashJson(expected));
});
