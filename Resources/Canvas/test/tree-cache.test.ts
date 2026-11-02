import test from 'node:test';
import assert from 'node:assert/strict';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
import { bigDocument } from './fixtures/big.ts';
import { oracleHashScope } from './fixtures/oracle.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import { reduce } from '../src/engine/reduce.ts';
import { hashScope, hashJson } from '../src/engine/hash.ts';
import { buildParents, isTrusted, trustOf } from '../src/engine/tree.ts';
import type { Command, DocumentState, Json, Operation } from '../src/engine/protocol.ts';
// Copy-on-write shares frozen nodes between states, and hashes and parents are cached on them. These tests hold the two ways
// that could go wrong: a mutable node reachable from two places, and a cached value that is not what a fresh computation gives.
const command = (state: DocumentState, operations: Operation[], scopeId = state.rootId): Command => ({ eventId: `e-${Math.random()}`, actorId: 'a', scopeId, branchId: state.branchId, baseRevision: state.revision, transactionId: 't', operations });
const base = () => reduce(bigDocument(60, 6), command(bigDocument(60, 6), [{ op: 'setProps', nodeId: 'g0', set: { warm: true }, unset: [] }]));   // a trusted state
const warm = (state: DocumentState) => { for (const id of Object.keys(state.nodes)) hashScope(state, id); return state; };
/** Every cached hash and the parent index equal what a from-scratch computation gives, and so does every node's hash. */
function assertFresh(state: DocumentState, label: string) {
  const t = trustOf(state); assert.ok(t, `${label}: the state is trusted`);
  assert.deepEqual([...t.index.parents].sort(), [...buildParents(state.nodes)].sort(), `${label}: parent index`);
  for (const id of Object.keys(state.nodes)) assert.equal(hashScope(state, id), oracleHashScope(state, id), `${label}: hash of ${id}`);
  for (const [id, hash] of t.index.hashes) assert.equal(hash, oracleHashScope(state, id), `${label}: cached hash of ${id}`);
  for (const id of t.index.pieces.keys()) assert.ok(Object.hasOwn(state.nodes, id), `${label}: cached piece for a node that no longer exists (${id})`);
  for (const id of t.index.parents.keys()) assert.ok(Object.hasOwn(state.nodes, id), `${label}: parent entry for a node that no longer exists (${id})`);
}
const OPS: [string, (s: DocumentState) => unknown[]][] = [
  ['setType', s => [{ op: 'setType', nodeId: 'g1', type: 'HStack' }]],
  ['setProps (set and unset)', s => [{ op: 'setProps', nodeId: 'g1', set: { a: { deep: [1, 2] } }, unset: [] }, { op: 'setProps', nodeId: 'g1', set: {}, unset: ['gap'] }]],
  ['text', s => [{ op: 'text', nodeId: 'n2_3', text: 'edited' }]],
  ['insert', s => [{ op: 'insert', parentId: 'g3', beforeId: 'n3_2', node: { id: 'fresh', type: 'text', props: { text: 'new' }, children: [] } }]],
  ['insert then edit the inserted node', s => [{ op: 'insert', parentId: 'g3', beforeId: null, node: { id: 'fresh', type: 'VStack', props: {}, children: [] } }, { op: 'insert', parentId: 'fresh', beforeId: null, node: { id: 'inner', type: 'text', props: { text: 'x' }, children: [] } }, { op: 'text', nodeId: 'inner', text: 'y' }]],
  ['move within a parent', s => [{ op: 'move', nodeId: 'n0_1', parentId: 'g0', beforeId: 'n0_0' }]],
  ['move across subtrees', s => [{ op: 'move', nodeId: 'n0_1', parentId: 'g4', beforeId: null }]],
  ['move a whole subtree', s => [{ op: 'move', nodeId: 'g2', parentId: 'g5', beforeId: null }]],
  ['move the same node twice', s => [{ op: 'move', nodeId: 'n1_0', parentId: 'g2', beforeId: null }, { op: 'move', nodeId: 'n1_0', parentId: 'g3', beforeId: null }]],
  ['remove a leaf', s => [{ op: 'remove', nodeId: 'n4_1' }]],
  ['remove a subtree', s => [{ op: 'remove', nodeId: 'g5' }]],
  ['remove then insert elsewhere', s => [{ op: 'remove', nodeId: 'g1' }, { op: 'insert', parentId: 'page', beforeId: null, node: { id: 'g1b', type: 'VStack', props: {}, children: [] } }]],
];
for (const [name, ops] of OPS) {
  test(`cache: after ${name}, every cached hash and the parent index equal a fresh computation, and the previous state is untouched`, () => {
    const before = warm(base()), snapshot = JSON.stringify(before);
    const hashesBefore = new Map(Object.keys(before.nodes).map(id => [id, hashScope(before, id)]));
    const after = reduce(before, command(before, ops(before) as Operation[]));
    assertFresh(after, name);
    assert.equal(JSON.stringify(before), snapshot, 'the state it was reduced from is unchanged');
    for (const [id, hash] of hashesBefore) assert.equal(hashScope(before, id), hash, `the previous state still hashes ${id} as it did`);
    assertFresh(before, `${name} (previous state)`);
    // And a second edit on top, over the cache the first one left.
    const again = reduce(after, command(after, [{ op: 'setProps', nodeId: 'g0', set: { second: 1 }, unset: [] }]));
    assertFresh(again, `${name} + another edit`);
  });
}
test('aliasing: nothing the engine hands out or holds is a mutable node shared with anyone else', () => {
  const caller = bigDocument(40, 4), snapshot = JSON.stringify(caller);
  const a = reduce(caller, command(caller, [{ op: 'setProps', nodeId: 'g0', set: { x: 1 }, unset: [] }]));
  assert.equal(JSON.stringify(caller), snapshot, 'the caller\'s document is not written to');
  for (const id of Object.keys(a.nodes)) assert.notEqual(a.nodes[id], caller.nodes[id], `${id} is not the caller's object`);
  caller.nodes.g1.props.late = 'caller edit'; caller.nodes.page.children.push('x'); caller.tombstones.push('t');
  assert.equal(Object.hasOwn(a.nodes.g1.props, 'late'), false); assert.equal(a.nodes.page.children.includes('x'), false); assert.equal(a.tombstones.length, 0);
  // Engine documents are frozen all the way down: an attempt to edit one in place cannot corrupt a state or its caches.
  assert.ok(isTrusted(a));
  assert.throws(() => { a.nodes.g1.props.late = 1; }, TypeError);
  assert.throws(() => { a.nodes.g1.children.push('x'); }, TypeError);
  assert.throws(() => { (a.nodes as any).extra = a.nodes.g1; }, TypeError);
  assert.throws(() => { (a.tombstones as string[]).push('x'); }, TypeError);
  assert.throws(() => { a.nodes.g1.type = 'other'; }, TypeError);
  const b = reduce(a, command(a, [{ op: 'text', nodeId: 'n0_0', text: 'b' }]));
  assert.equal(b.nodes.g1, a.nodes.g1, 'untouched nodes are shared, and that is safe because they are frozen');
  assert.notEqual(b.nodes.n0_0, a.nodes.n0_0, 'the edited node is a new object');
  assert.equal(b.nodes.g0, a.nodes.g0, 'its ancestors hold ids, not nodes, so they are the same frozen objects (only their cached hashes are dropped)');
  assert.equal(a.nodes.n0_0.props.text, 'Item 0.0', 'the state it was reduced from still holds the old text');
});
test('aliasing: a command\'s own objects are not retained by the document it produced', () => {
  const s = base(), node = { id: 'ins', type: 'VStack', props: { nest: { v: 1 } as Json }, children: [] as string[] };
  const cmd = command(s, [{ op: 'insert', parentId: 'g0', beforeId: null, node }, { op: 'setProps', nodeId: 'g1', set: { shared: { v: 1 } }, unset: [] }]);
  const out = reduce(s, cmd);
  (node.props.nest as any).v = 2; ((cmd.operations[1] as any).set.shared as any).v = 2; node.children.push('late');
  assert.deepEqual(out.nodes.ins.props.nest, { v: 1 }); assert.deepEqual(out.nodes.g1.props.shared, { v: 1 }); assert.deepEqual(out.nodes.ins.children, []);
});
test('aliasing: the engine\'s state getter and its history views are copies, and the caller\'s initial document is its own', async () => {
  const host = new MemoryCanvasHost(), initial = pageFixture(); host.seed(initial);
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', snapshotEvery: 2 });
  await engine.submit(setPropsCommand(engine.state, 'sidebar', { width: 1 }));
  const got = engine.state; got.nodes.sidebar.props.width = 'tampered'; got.nodes.page.children.length = 0;
  assert.equal(engine.state.nodes.sidebar.props.width, 1); assert.equal(engine.state.nodes.page.children.length, 2);
  initial.nodes.sidebar.props.width = 'caller edit after open';
  await engine.recover();
  assert.equal(engine.state.nodes.sidebar.props.width, 1);
});
test('aliasing: a checkpoint holds its own copy of the nodes it froze, so a later edit and a restore cannot reach it', async () => {
  const host = new MemoryCanvasHost(), initial = pageFixture(); host.seed(initial);
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', snapshotEvery: 100 });
  await engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: 'page', expectedRevision: engine.state.revision, label: 'C', parentCheckpointId: null, capture: null });
  const frozen = (engine as any).checkpointIndex.get('C'), state = (engine as any).current.state as DocumentState;
  for (const id of Object.keys(frozen.nodes)) assert.notEqual(frozen.nodes[id], state.nodes[id], `${id} of the checkpoint is not the state's node`);
  const hashAtCheckpoint = hashJson(frozen.nodes as unknown as Json);
  await engine.submit(setPropsCommand(engine.state, 'sidebar', { width: 5 }));
  assert.equal(hashJson(frozen.nodes as unknown as Json), hashAtCheckpoint);
});
// -- the index after each way a state comes to exist -----------------------------------------------------------------
async function populated(sealing: boolean) {
  const host = new MemoryCanvasHost(); host.sealSnapshots = sealing; host.seed(pageFixture());
  const options = { lease: host.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 5 };
  const e = await CanvasEngine.open(host, 'canvas-a', options);
  const edit = (id: string, width: number) => { const c = setPropsCommand(e.state, 'sidebar', { width }); c.eventId = id; c.transactionId = `tx-${id}`; return e.submit(c); };
  await edit('a', 1); await edit('b', 2);
  await e.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C1', scopeId: 'page', expectedRevision: e.state.revision, label: 'C1', parentCheckpointId: null, capture: null });
  await edit('c', 3); await edit('d', 4); await edit('f', 5);
  await e.submit({ ...command(e.state, [{ op: 'insert', parentId: 'sidebar', beforeId: null, node: { id: 'extra', type: 'text', props: { text: 'x' }, children: [] } }, { op: 'remove', nodeId: 'search' }], 'page'), eventId: 'shape', transactionId: 'shape' });
  return { e, host, options, edit };
}
const current = (e: CanvasEngine) => (e as any).current.state as DocumentState;
test('index: after a restore, the state it produced is revalidated and indexed from scratch, and the next edit starts from a correct cache', async () => {
  const { e, edit } = await populated(false);
  warm(current(e));
  const r = { eventId: 'restore', actorId: 'user', checkpointId: 'C1', scopeId: 'page', expectedRevision: e.state.revision, expectedScopeHash: hashScope(current(e), 'page'), statePolicy: 'preserve-compatible' as const, insertion: null };
  const plan = await e.previewRestore(r); await e.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash });
  assert.equal(isTrusted(current(e)), false, 'a restore result is not engine-reduced, so it is not trusted yet');
  for (const id of Object.keys(current(e).nodes)) assert.equal(hashScope(current(e), id), oracleHashScope(current(e), id), `restored: hash of ${id}`);
  await edit('after-restore', 77);
  assertFresh(current(e), 'after an edit on top of a restore'); assert.ok(Object.hasOwn(current(e).nodes, 'search'), 'the restore brought the removed node back');
});
test('index: after a history apply (undo and back), the state is rebuilt from scratch and stays correct through the next edits', async () => {
  const { e, edit } = await populated(false);
  const request = { eventId: 'h1', actorId: 'a', scopeId: 'page', direction: 'select', targetId: 'C1', expectedRevision: e.state.revision, statePolicy: 'preserve-compatible', insertion: null } as any;
  const plan = await e.previewHistory(request); await e.submit({ kind: 'history.apply', request, planHash: plan.planHash } as any);
  for (const id of Object.keys(current(e).nodes)) assert.equal(hashScope(current(e), id), oracleHashScope(current(e), id), `history: hash of ${id}`);
  await edit('h2', 9); assertFresh(current(e), 'after an edit on top of a history apply');
  const undo = { eventId: 'h3', actorId: 'a', scopeId: 'page', direction: 'undo', targetId: null, expectedRevision: e.state.revision, statePolicy: 'preserve-compatible', insertion: null } as any;
  const undoPlan = await e.previewHistory(undo); await e.submit({ kind: 'history.apply', request: undo, planHash: undoPlan.planHash } as any);
  await edit('h4', 10); assertFresh(current(e), 'after undo and another edit');
});
test('index: after recovery from a sealed snapshot the index is built fresh from the snapshot state and matches full replay', async () => {
  const { host, options } = await populated(true);
  const fast = await CanvasEngine.open(host, 'canvas-a', options);
  assert.equal(fast.recoveryStatus!.mode, 'snapshot');
  const state = current(fast); assertFresh(state, 'sealed start');
  const c = setPropsCommand(fast.state, 'sidebar', { width: 123 }); c.eventId = 'more'; c.transactionId = 'tx-more'; await fast.submit(c);
  assertFresh(current(fast), 'sealed start + an edit');
  delete (host.bundle.snapshot as any).sealed;
  const full = await CanvasEngine.open(host, 'canvas-a', options);
  assert.equal(full.recoveryStatus!.mode, 'full'); assertFresh(current(full), 'full replay');
  assert.equal(JSON.stringify(current(full)), JSON.stringify(current(fast)));
});
test('index: a trusted state that is spread into a different root, different tombstones or extra keys is not trusted', () => {
  const s = base();
  assert.equal(isTrusted(s), true);
  assert.equal(isTrusted({ ...s, rootId: 'g0' }), false);
  assert.equal(isTrusted({ ...s, tombstones: [] }), false);
  assert.equal(isTrusted({ ...s, extra: 1 } as any), false);
  assert.equal(isTrusted({ ...s, revision: '' }), false);
  assert.equal(isTrusted({ ...s, nodes: { ...s.nodes } }), false);
  // A hand-built state with the same shape goes through full validation and gets the same answers.
  const copy = structuredClone(s); assert.equal(isTrusted(copy), false);
  for (const id of Object.keys(copy.nodes)) assert.equal(hashScope(copy, id), oracleHashScope(copy, id));
  const edited = reduce(copy, command(copy, [{ op: 'text', nodeId: 'n0_0', text: 'z' }])); assertFresh(edited, 'from a hand-built state');
});
test('index: a graph that is not a tree is still refused by the tree hash, as before', () => {
  const s = structuredClone(bigDocument(8, 2)); s.nodes.g0.children.push('g0');
  assert.throws(() => hashScope(s, 'page'), /invalid scope graph/); assert.throws(() => oracleHashScope(s, 'page'), /invalid scope graph/);
  assert.throws(() => hashScope(bigDocument(8, 2), 'ghost'), /invalid scope graph/);
});
