import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson, hashScope } from '../src/engine/hash.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';
import { captureCheckpoint, loadCheckpoint, jsonBytes } from '../src/engine/checkpoints.ts';
import { planRestore, applyRestore } from '../src/engine/restore.ts';
import { emptyDependencies } from '../src/engine/dependencies.ts';
import { hashBytes } from '../src/host/storage.ts';

async function fixture() {
  const host = new MemoryCanvasHost(), initial = pageFixture();
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
  const cp = { kind: 'checkpoint.create' as const, eventId: 'checkpoint', actorId: 'tester', checkpointId: 'C1', scopeId: 'page', expectedRevision: initial.revision, label: 'C1', parentCheckpointId: null, capture: null };
  await engine.submit(cp);
  const edit = async (operations: any[]) => engine.submit({ eventId: `edit-${engine.lastSeq}`, actorId: 'tester', transactionId: 'tx', scopeId: 'page', branchId: engine.state.branchId, baseRevision: engine.state.revision, operations });
  const request = (scopeId = 'sidebar') => ({ eventId: 'restore', actorId: 'tester', checkpointId: 'C1', scopeId, expectedRevision: engine.state.revision, expectedScopeHash: engine.state.nodes[scopeId] ? hashScope(engine.state, scopeId) : hashJson(null), statePolicy: 'preserve-compatible' as const, insertion: null as { parentId: string; beforeId: string | null } | null });
  return { engine, host, cp, edit, request };
}
for (const scenario of ['moved-out', 'deleted-root', 'missing-parent', 'bad-anchor', 'stale-revision', 'stale-hash'] as const) {
  test(`restore refuses ${scenario} without writes or publication`, async () => {
    const { engine, host, edit, request } = await fixture();
    if (scenario === 'moved-out') await edit([{ op: 'move', nodeId: 'search', parentId: 'page', beforeId: null }]);
    if (['deleted-root', 'missing-parent', 'bad-anchor'].includes(scenario)) await edit([{ op: 'remove', nodeId: 'sidebar' }]);
    const r = request();
    if (scenario === 'missing-parent') r.insertion = { parentId: 'absent', beforeId: null };
    if (scenario === 'bad-anchor') r.insertion = { parentId: 'page', beforeId: 'absent' };
    if (scenario === 'stale-revision') r.expectedRevision = 'old';
    if (scenario === 'stale-hash') r.expectedScopeHash = hashJson('wrong');
    const before = { state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size };
    const plan = await engine.previewRestore(r);
    assert.ok(plan.conflicts.length, scenario);
    await assert.rejects(engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash }));
    assert.deepEqual({ state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size }, before);
  });
}
test('deleted root is restored only into an explicit existing parent/slot with historical IDs', async () => {
  const { engine, edit, request } = await fixture();
  await edit([{ op: 'remove', nodeId: 'sidebar' }]);
  const r = request(); r.insertion = { parentId: 'page', beforeId: 'main' };
  const plan = await engine.previewRestore(r); assert.deepEqual(plan.conflicts, []);
  await engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash });
  assert.deepEqual(engine.state.nodes.page.children, ['sidebar', 'main']);
  assert.ok(engine.state.nodes.search); assert.ok(!engine.state.tombstones.includes('search'));
});
test('preview is mandatory; later sibling edit invalidates an otherwise identical scope plan', async () => {
  const { engine, edit, request, host } = await fixture();
  const r = request(); const plan = await engine.previewRestore(r);
  await assert.rejects(engine.submit({ kind: 'restore.apply', request: r, planHash: hashJson('invented') }));
  await edit([{ op: 'text', nodeId: 'main', text: 'concurrent' }]);
  const seq = host.bundle.lastSeq;
  await assert.rejects(engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash }));
  assert.equal(host.bundle.lastSeq, seq);
});
test('checkpoint grouping is immutable and distinct from restore provenance; unchanged node blobs share', async () => {
  const { engine, cp, edit } = await fixture();
  const original = engine.checkpoints[0];
  await engine.submit({ ...cp, eventId: 'nested', checkpointId: 'nested', scopeId: 'sidebar', parentCheckpointId: 'C1' });
  await edit([{ op: 'text', nodeId: 'main', text: 'new main' }]);
  await engine.submit({ ...cp, eventId: 'C2', checkpointId: 'C2', expectedRevision: engine.state.revision });
  assert.deepEqual(engine.checkpoints[0], original);
  assert.equal(engine.checkpoints[1].parentCheckpointId, 'C1');
  assert.deepEqual(engine.checkpoints[0].nodes.search, engine.checkpoints[2].nodes.search);
  assert.notDeepEqual(engine.checkpoints[0].nodes.page, engine.checkpoints[2].nodes.page);
});
test('surviving root retains its current parent/slot and restored ordering excludes newer descendants', async () => {
  const { engine, edit, request } = await fixture();
  await edit([{ op: 'insert', parentId: 'page', beforeId: null, node: { id: 'holder', type: 'VStack', props: {}, children: [] } }, { op: 'move', nodeId: 'sidebar', parentId: 'holder', beforeId: null }, { op: 'insert', parentId: 'sidebar', beforeId: 'search', node: { id: 'new-child', type: 'Text', props: { text: 'new' }, children: [] } }]);
  const r = request(), plan = await engine.previewRestore(r);
  await engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash });
  assert.deepEqual(engine.state.nodes.holder.children, ['sidebar']);
  assert.deepEqual(engine.state.nodes.sidebar.children, ['search']); assert.ok(!engine.state.nodes['new-child']);
  assert.equal(engine.history.at(-1)?.sourceCheckpointId, 'C1');
});
test('foreign document, uncontained selected root and live ID collision are explicit conflicts', () => {
  const state = pageFixture(), options = { id: 'C', label: 'C', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1 as const, resources: [], actions: [], kit: null, nodeReferences: [] } };
  const c = captureCheckpoint(state, 'sidebar', options).hydrated;
  const request = { eventId: 'r', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: state.revision, expectedScopeHash: hashScope(state, 'sidebar'), statePolicy: 'preserve-compatible' as const, insertion: null };
  const foreign = structuredClone(c); foreign.checkpoint.documentId = 'foreign';
  assert.ok(planRestore(state, foreign, request, emptyDependencies()).conflicts.some(c => c.code === 'identity'));
  const missing = { ...request, scopeId: 'main', expectedScopeHash: hashScope(state, 'main') };
  assert.ok(planRestore(state, c, missing, emptyDependencies()).conflicts.some(c => c.code === 'identity'));
  const collision = structuredClone(state); collision.nodes.page.children = ['main', 'search']; delete collision.nodes.sidebar; collision.tombstones.push('sidebar');
  const p = planRestore(collision, c, { ...request, expectedScopeHash: hashJson(null), insertion: { parentId: 'page', beforeId: null } }, emptyDependencies());
  assert.ok(p.conflicts.some(c => c.nodeIds.includes('search') && /ownership|collision|outside/i.test(c.explanation)));
  assert.throws(() => applyRestore(collision, c, p));
});
test('storage failure and lost acknowledgment preserve candidate privacy; original restore retry dedups before stale preview', async () => {
  const { engine, edit, request, host, cp } = await fixture();
  await edit([{ op: 'setProps', nodeId: 'sidebar', set: { width: 320 }, unset: [] }]);
  const r = request(), plan = await engine.previewRestore(r), command = { kind: 'restore.apply' as const, request: r, planHash: plan.planHash };
  const before = engine.state;
  host.failNextAppend('disk-full'); await assert.rejects(engine.submit(command), /disk-full/); assert.deepEqual(engine.state, before);
  host.loseAck = true; await assert.rejects(engine.submit(command), /ack-lost/); assert.deepEqual(engine.state, before);
  assert.equal((await engine.submit(command)).duplicate, true); assert.equal(engine.state.nodes.sidebar.props.width, 160);
  await edit([{ op: 'text', nodeId: 'main', text: 'after restore' }]);
  const current = engine.state, seq = engine.lastSeq;
  assert.equal((await engine.submit(command)).duplicate, true); assert.deepEqual(engine.state, current); assert.equal(engine.lastSeq, seq);
  assert.equal((await engine.submit(cp)).firstSeq, 1);
  host.enabled = false; await assert.rejects(engine.submit(command), /authority/);
});
test('missing retained bytes conflict before storage; both raw and semantic Merkle corruption refuse recovery', async () => {
  const { engine, request, host } = await fixture();
  const r = request(), plan = await engine.previewRestore(r), cp = engine.checkpoints[0];
  host.blobs.delete(cp.nodes.search.blobHash);
  const before = { seq: host.bundle.lastSeq, blobs: host.blobs.size, state: engine.state };
  assert.ok((await engine.previewRestore(r)).conflicts.some(c => c.code === 'dependency'));
  await assert.rejects(engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash }));
  assert.deepEqual({ seq: host.bundle.lastSeq, blobs: host.blobs.size, state: engine.state }, before);
  await assert.rejects(engine.recover(), /blob/); assert.deepEqual(engine.state, before.state);
  const captured = captureCheckpoint(pageFixture(), 'page', { id: 'C', label: 'C', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: null, nodeReferences: [] } });
  const blobs = new Map(captured.blobs.map(b => [b.hash, b.bytes]));
  const modified = structuredClone(captured.checkpoint); modified.nodes.page.hash = hashJson('forged-semantic-hash');
  const { manifestBlobHash, ...metadata } = modified; const bytes = jsonBytes(metadata); modified.manifestBlobHash = hashBytes(bytes); blobs.set(modified.manifestBlobHash, bytes);
  await assert.rejects(loadCheckpoint(modified, async h => blobs.get(h)!), /semantic hash/);
});
test('scoped checkpoints retain external node references without capturing or resurrecting the external tree', async () => {
  const host = new MemoryCanvasHost(), initial = pageFixture(); initial.nodes.sidebar.props.nodeRefs = ['main'];
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
  await engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: initial.revision, label: 'scope', parentCheckpointId: null, capture: null });
  const request = () => ({ eventId: 'r', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'sidebar'), statePolicy: 'preserve-compatible' as const, insertion: null });
  assert.deepEqual((await engine.previewRestore(request())).conflicts, []);
  await engine.submit({ eventId: 'delete-main', actorId: 'a', transactionId: 'tx', scopeId: 'page', branchId: 'main', baseRevision: engine.state.revision, operations: [{ op: 'remove', nodeId: 'main' }] });
  const plan = await engine.previewRestore(request());
  assert.ok(plan.conflicts.some(c => c.code === 'dependency' && c.explanation.includes('main')));
});
test('scoped and contained document captures detect changed inherited profile; explicit scoped profile isolates it', async () => {
  for (const scope of ['sidebar', 'page']) {
    const host = new MemoryCanvasHost(), initial = pageFixture(); initial.nodes.page.props.osProfile = 'macOS-15-v2';
    const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
    await engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: scope, expectedRevision: initial.revision, label: 'profile15', parentCheckpointId: null, capture: null });
    await engine.submit({ eventId: 'profile26', actorId: 'a', transactionId: 'tx', scopeId: 'page', branchId: 'main', baseRevision: engine.state.revision, operations: [{ op: 'setProps', nodeId: 'page', set: { osProfile: 'macOS-26-v2' }, unset: [] }] });
    const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'sidebar'), statePolicy: 'preserve-compatible' as const, insertion: null };
    const before = { seq: host.bundle.lastSeq, blobs: host.blobs.size, state: engine.state };
    const plan = await engine.previewRestore(request);
    assert.ok(plan.conflicts.some(c => c.code === 'dependency' && /profile/.test(c.explanation)), scope);
    await assert.rejects(engine.submit({ kind: 'restore.apply', request, planHash: plan.planHash }));
    assert.deepEqual({ seq: host.bundle.lastSeq, blobs: host.blobs.size, state: engine.state }, before);
  }
  const initial = pageFixture(); initial.nodes.page.props.osProfile = 'macOS-15-v2'; initial.nodes.sidebar.props.osProfile = 'macOS-15-v2';
  const c = captureCheckpoint(initial, 'sidebar', { id: 'C', label: 'isolated', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: null, nodeReferences: [] } }).hydrated;
  const live = structuredClone(initial); live.nodes.page.props.osProfile = 'macOS-26-v2';
  assert.deepEqual(planRestore(live, c, { eventId: 'r', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: live.revision, expectedScopeHash: hashScope(live, 'sidebar'), statePolicy: 'preserve-compatible', insertion: null }, emptyDependencies()).conflicts, []);
});
