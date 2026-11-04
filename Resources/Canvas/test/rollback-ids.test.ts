import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson, hashScope } from '../src/engine/hash.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';
import { compDocument, openPinned, rootProps, declaration, checkpoint } from './fixtures/comp.ts';

// A rollback (restore, history select/undo/branch) frees the IDs it removes; an explicit delete retires them for good.
// A removed ID stays tombstoned while a durable reference still names it: a retained checkpoint or an annotation/feedback anchor.
async function setup(snapshotEvery = 100, sealed = false) {
  const host = new MemoryCanvasHost(); host.sealSnapshots = sealed;
  const options = { lease: host.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  let n = 0;
  const edit = (operations: any[], scopeId = 'page') => engine.submit({ eventId: `edit-${++n}`, actorId: 'tester', transactionId: `tx-${n}`, scopeId, branchId: engine.state.branchId, baseRevision: engine.state.revision, operations });
  const add = (id: string, parentId = 'page', extra: Record<string, unknown> = {}) => edit([{ op: 'insert', parentId, beforeId: null, node: { id, type: 'VStack', props: {}, children: [], ...extra } }]);
  const checkpoint = (id: string, scopeId = 'page') => engine.submit({ kind: 'checkpoint.create', eventId: `cp-${id}`, actorId: 'tester', checkpointId: id, scopeId, expectedRevision: engine.state.revision, label: id, parentCheckpointId: null, capture: null });
  const restore = async (checkpointId: string, scopeId = 'page') => {
    const request = { eventId: `restore-${++n}`, actorId: 'tester', checkpointId, scopeId, expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, scopeId), statePolicy: 'preserve-compatible' as const, insertion: null };
    const plan = await engine.previewRestore(request);
    assert.deepEqual(plan.conflicts, []);
    await engine.submit({ kind: 'restore.apply', request, planHash: plan.planHash });
    return request.eventId;
  };
  const select = async (targetId: string, scopeId = 'page') => {
    const request = { eventId: `select-${++n}`, actorId: 'tester', scopeId, direction: 'select', targetId, expectedRevision: engine.state.revision, statePolicy: 'preserve-compatible', insertion: null } as any;
    const plan = await (engine as any).previewHistory(request);
    assert.deepEqual(plan.conflicts, []);
    await engine.submit({ kind: 'history.apply', request, planHash: plan.planHash } as any);
  };
  const comment = (nodeId: string) => engine.submit({ kind: 'annotation.create', eventId: `comment-${++n}`, actorId: 'user', threadId: `thread-${n}`, nodeId, subjectRevision: engine.state.revision, text: 'Look here', cropHash: null } as any);
  return { host, options, engine, edit, add, checkpoint, restore, select, comment };
}
const refuses = (promise: Promise<unknown>) => assert.rejects(promise, /ID cannot be reused/);

test('a rollback frees a node added after the checkpoint and never referenced', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base'); await add('home'); await restore('base');
  assert.ok(!engine.state.nodes.home); assert.ok(!engine.state.tombstones.includes('home'));
  await add('home'); assert.ok(engine.state.nodes.home);
});

test('Planning retry: stream adds home, rollback to base, stream adds home again, checkpoint and export work', async () => {
  const initial = compDocument();
  for (const id of ['home-title', 'home-go', 'home']) { delete initial.nodes[id]; initial.nodes.root.children = initial.nodes.root.children.filter(c => c !== id); }
  const { engine } = await openPinned(new MemoryCanvasHost(), initial);
  await engine.submit(rootProps(engine.state, declaration({ screens: [{ id: 'settings', label: 'Settings' }], defaultScreen: 'settings' })));
  await checkpoint(engine, 'base');
  let n = 0;
  const stream = (title: string) => engine.submit({ eventId: `stream-${++n}`, actorId: 'agent', scopeId: 'root', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: `stream-tx-${n}`, operations: [
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'home', type: 'VStack', props: { padding: 16 }, children: [] } },
    { op: 'insert', parentId: 'home', beforeId: null, node: { id: 'home-title', type: 'Text', props: { text: title, style: 'title' }, children: [] } },
    { op: 'setProps', nodeId: 'root', set: declaration(), unset: [] }] });
  await stream('first try');
  const request = { eventId: 'retry-restore', actorId: 'agent', checkpointId: 'base', scopeId: 'root', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'root'), statePolicy: 'preserve-compatible' as const, insertion: null };
  const plan = await engine.previewRestore(request); assert.deepEqual(plan.conflicts, []);
  await engine.submit({ kind: 'restore.apply', request, planHash: plan.planHash });
  assert.ok(!engine.state.nodes.home);
  await stream('retry');
  assert.equal(engine.state.nodes['home-title'].props.text, 'retry');
  await checkpoint(engine, 'comp-r1');
  const out = await engine.exportCheckpoint('comp-r1');
  assert.ok(out.html.length > 0);
});

test('an ID a retained checkpoint names stays tombstoned and refused', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base'); await add('home'); await checkpoint('with-home'); await restore('base');
  assert.ok(engine.state.tombstones.includes('home'));
  await refuses(add('home'));
});

test('an ID an annotation is anchored to stays tombstoned', async () => {
  const { engine, add, checkpoint, restore, comment } = await setup();
  await checkpoint('base'); await add('home'); await add('other'); await comment('home'); await restore('base');
  assert.ok(engine.state.tombstones.includes('home')); assert.ok(!engine.state.tombstones.includes('other'));
  await refuses(add('home')); await add('other');
});

test('an ID a sent comment context selects stays tombstoned', async () => {
  const { engine, host, add, checkpoint, restore } = await setup();
  await checkpoint('base'); await add('home'); await add('other');
  const frozen = engine.freezeFeedback(engine.state.revision, { nodeId: 'home', subjectRevision: engine.state.revision }, 'revise-selection');
  const send = { kind: 'feedback.send', eventId: 'send', actorId: 'user', descriptor: { messageId: 'message', destinationSessionId: 'session-a', destinationGeneration: 'g', action: 'revise-selection', contextHash: frozen.contextHash }, context: frozen.context } as any;
  host.intents.set('intent', hashJson(send.descriptor)); await engine.submit(send, 'intent');
  await restore('base');
  assert.ok(engine.state.tombstones.includes('home')); assert.ok(!engine.state.tombstones.includes('other'));
});

test('an explicit delete still retires the ID permanently', async () => {
  const { engine, edit, add, checkpoint, restore } = await setup();
  await add('home'); await edit([{ op: 'remove', nodeId: 'home' }]);
  await refuses(add('home'));
  await checkpoint('base'); await add('other'); await restore('base');
  assert.ok(engine.state.tombstones.includes('home')); await refuses(add('home'));
});

test('an ID the abandoned span deleted is released; one deleted before the checkpoint is not', async () => {
  const { engine, edit, add, checkpoint, restore } = await setup();
  await add('old'); await edit([{ op: 'remove', nodeId: 'old' }]);
  await checkpoint('base'); await add('tmp'); await edit([{ op: 'remove', nodeId: 'tmp' }]);
  await restore('base');
  assert.ok(engine.state.tombstones.includes('old')); assert.ok(!engine.state.tombstones.includes('tmp'));
  await add('tmp'); await refuses(add('old'));
});

test('a scoped restore only releases IDs inside the scope', async () => {
  const { engine, edit, add, checkpoint, restore } = await setup();
  await add('gone'); await edit([{ op: 'remove', nodeId: 'gone' }]);
  await checkpoint('base');
  await add('in-sidebar', 'sidebar'); await add('outside'); await add('dead-outside'); await edit([{ op: 'remove', nodeId: 'dead-outside' }]);
  await restore('base', 'sidebar');
  assert.ok(!engine.state.tombstones.includes('in-sidebar'));
  assert.ok(engine.state.nodes.outside);
  assert.ok(engine.state.tombstones.includes('dead-outside')); assert.ok(engine.state.tombstones.includes('gone'));
  await add('in-sidebar', 'sidebar'); await refuses(add('dead-outside'));
});

test('a scoped restore frees the IDs the span deleted inside the scope, and only those', async () => {
  const { engine, edit, add, checkpoint, restore, comment } = await setup();
  await add('gone'); await edit([{ op: 'remove', nodeId: 'gone' }]);                       // deleted before the checkpoint
  await checkpoint('base');
  await add('in-scope', 'sidebar'); await add('in-parent', 'sidebar'); await add('in-child', 'in-parent');
  await add('noted', 'sidebar'); await comment('noted');
  await add('out-scope'); await add('moved-out', 'sidebar'); await add('moved-in');
  await edit([{ op: 'move', nodeId: 'moved-out', parentId: 'page', beforeId: null }, { op: 'move', nodeId: 'moved-in', parentId: 'sidebar', beforeId: null }]);
  await edit([{ op: 'remove', nodeId: 'in-scope' }, { op: 'remove', nodeId: 'in-parent' }, { op: 'remove', nodeId: 'noted' }, { op: 'remove', nodeId: 'out-scope' }, { op: 'remove', nodeId: 'moved-out' }, { op: 'remove', nodeId: 'moved-in' }]);
  await restore('base', 'sidebar');
  assert.deepEqual(engine.state.tombstones, ['gone', 'moved-out', 'noted', 'out-scope']);
  await add('in-scope', 'sidebar'); await add('in-child', 'in-scope'); await add('moved-in', 'sidebar');
  for (const id of ['gone', 'out-scope', 'moved-out', 'noted']) await refuses(add(id, 'sidebar'));
});

test('history select follows the restore rule', async () => {
  const { engine, add, checkpoint, select, comment } = await setup();
  await checkpoint('base'); await add('home'); await add('keep'); await comment('keep');
  await select('base');
  assert.ok(!engine.state.tombstones.includes('home'));
  assert.ok(engine.state.tombstones.includes('keep'), 'a comment still names keep');
  await add('home');
});

test('branch adoption of a source without the scope frees the removed IDs like a restore does', async () => {
  const { engine, add, checkpoint, comment } = await setup();
  await checkpoint('base');
  await engine.submit({ kind: 'branch.fork', eventId: 'fork-b', actorId: 'tester', branchId: 'b', label: 'b', expectedRevision: engine.state.revision } as any);
  await add('home'); await add('home-child', 'home'); await add('home-noted', 'home'); await comment('home-noted');
  const request = { eventId: 'adopt-main', actorId: 'tester', scopeId: 'home', direction: 'branch', targetId: 'main', expectedRevision: engine.state.revision, statePolicy: 'preserve-compatible', insertion: null } as any;
  const plan = await (engine as any).previewHistory(request);
  assert.deepEqual(plan.conflicts, []); assert.equal(plan.restore, null); assert.deepEqual(plan.released, ['home-child'], 'home is in the comment\'s ancestry, so it stays');
  await engine.submit({ kind: 'history.apply', request, planHash: plan.planHash } as any);
  assert.ok(!engine.state.nodes.home);
  assert.deepEqual(engine.state.tombstones, ['home', 'home-noted']);
  await refuses(add('home'));
});

test('journals recorded before the change replay with their original state and revisions', async () => {
  const fixture = JSON.parse(readFileSync(new URL('./fixtures/restore-old-rule-v1.json', import.meta.url), 'utf8'));
  assert.equal(fixture.producerCommit, 'cc81d86d');
  assert.deepEqual(fixture.expectedState.tombstones, ['extra', 'home', 'home-title']);
  const states: string[] = [];
  for (const useSnapshot of [true, false]) {
    const host = new MemoryCanvasHost(); host.bundle = structuredClone(fixture.bundle);
    if (!useSnapshot) host.bundle.snapshot = null; else assert.ok(host.bundle.snapshot);
    for (const [hash, bytes] of Object.entries(fixture.blobs)) host.blobs.set(hash, new Uint8Array(Buffer.from(bytes as string, 'base64')));
    const e = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: fixture.initial, sessionId: 'session-a' });
    assert.deepEqual(e.state, fixture.expectedState);
    assert.deepEqual(host.bundle.events, fixture.bundle.events);
    states.push(hashJson(e.state as any));
  }
  assert.equal(states[0], states[1]); assert.equal(states[0], hashJson(fixture.expectedState));
});

test('sealed-snapshot recovery and full replay agree on new-rule rollbacks', async () => {
  const { engine, host, options, edit, add, checkpoint, restore, select, comment } = await setup(4, true);
  await checkpoint('base'); await add('home'); await add('noted'); await comment('noted'); await restore('base');
  await add('home'); await add('tmp'); await edit([{ op: 'remove', nodeId: 'tmp' }]); await restore('base', 'sidebar');
  await select('base'); await add('home');
  // Seal a snapshot, then put a whole-document rollback and a reuse of the freed ID after it, in the tail.
  while (engine.lastSeq % 4 !== 0) await edit([{ op: 'setProps', nodeId: 'sidebar', set: { pad: engine.lastSeq }, unset: [] }]);
  const through = host.bundle.snapshot!.throughSeq;
  await restore('base'); await add('home'); await add('tmp');
  assert.ok(through > 0 && through < host.bundle.lastSeq && host.bundle.snapshot!.sealed);
  const clone = () => Object.assign(new MemoryCanvasHost(), { bundle: structuredClone(host.bundle), blobs: new Map(host.blobs) });
  const fullHost = clone(); fullHost.bundle.snapshot = null;
  const fast = await CanvasEngine.open(clone(), 'canvas-a', { ...options, lease: host.lease }), full = await CanvasEngine.open(fullHost, 'canvas-a', { ...options, lease: fullHost.lease });
  await fast.verified(); await full.verified();
  assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(full.recoveryStatus!.mode, 'full');
  assert.deepEqual(fast.state, engine.state); assert.deepEqual(full.state, engine.state);
  assert.ok(engine.state.tombstones.includes('noted')); assert.ok(!engine.state.tombstones.includes('home'));
  for (const e of [fast, full]) await refuses(e.submit({ eventId: 'noted-again', actorId: 't', transactionId: 'x', scopeId: 'page', branchId: e.state.branchId, baseRevision: e.state.revision, operations: [{ op: 'insert', parentId: 'page', beforeId: null, node: { id: 'noted', type: 'VStack', props: {}, children: [] } }] }));
});

test('a scoped restore that frees span-deleted IDs replays identically from a sealed snapshot and from the full journal', async () => {
  const { engine, host, options, edit, add, checkpoint, restore } = await setup(4, true);
  await checkpoint('base'); await add('in-scope', 'sidebar'); await add('out-scope'); await edit([{ op: 'remove', nodeId: 'in-scope' }, { op: 'remove', nodeId: 'out-scope' }]);
  while (engine.lastSeq % 4 !== 0) await edit([{ op: 'setProps', nodeId: 'sidebar', set: { pad: engine.lastSeq }, unset: [] }]);
  await restore('base', 'sidebar'); await add('in-scope', 'sidebar');
  assert.ok(host.bundle.snapshot!.sealed && host.bundle.snapshot!.throughSeq < host.bundle.lastSeq);
  const clone = () => Object.assign(new MemoryCanvasHost(), { bundle: structuredClone(host.bundle), blobs: new Map(host.blobs) });
  const fullHost = clone(); fullHost.bundle.snapshot = null;
  const fast = await CanvasEngine.open(clone(), 'canvas-a', { ...options, lease: host.lease }), full = await CanvasEngine.open(fullHost, 'canvas-a', { ...options, lease: fullHost.lease });
  await fast.verified(); await full.verified();
  assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(full.recoveryStatus!.mode, 'full');
  assert.deepEqual(fast.state, engine.state); assert.deepEqual(full.state, engine.state);
  assert.deepEqual(engine.state.tombstones, ['out-scope']);
});

// P2-1: a deletion's location is where the node was when its CURRENT tombstone was made, with the command's operations applied in order.
const sidebarScenarios = {
  'reuse across scopes, inside first': async (t: any) => {
    await t.add('tmp', 'sidebar'); await t.edit([{ op: 'remove', nodeId: 'tmp' }]); await t.restore('base');
    await t.add('tmp'); await t.edit([{ op: 'remove', nodeId: 'tmp' }]); await t.restore('base', 'sidebar');
    return { retired: ['tmp'], freed: [] };
  },
  'reuse across scopes, outside first': async (t: any) => {
    await t.add('tmp'); await t.edit([{ op: 'remove', nodeId: 'tmp' }]); await t.restore('base');
    await t.add('tmp', 'sidebar'); await t.edit([{ op: 'remove', nodeId: 'tmp' }]); await t.restore('base', 'sidebar');
    return { retired: [], freed: ['tmp'] };
  },
  'moved out and deleted in one command': async (t: any) => {
    await t.add('mv', 'sidebar'); await t.edit([{ op: 'move', nodeId: 'mv', parentId: 'page', beforeId: null }, { op: 'remove', nodeId: 'mv' }]); await t.restore('base', 'sidebar');
    return { retired: ['mv'], freed: [] };
  },
  'moved in and deleted in one command': async (t: any) => {
    await t.add('mi'); await t.edit([{ op: 'move', nodeId: 'mi', parentId: 'sidebar', beforeId: null }, { op: 'remove', nodeId: 'mi' }]); await t.restore('base', 'sidebar');
    return { retired: [], freed: ['mi'] };
  },
  'inserted and deleted in one command inside the scope': async (t: any) => {
    await t.edit([{ op: 'insert', parentId: 'sidebar', beforeId: null, node: { id: 'blink', type: 'VStack', props: {}, children: [] } }, { op: 'remove', nodeId: 'blink' }]); await t.restore('base', 'sidebar');
    return { retired: [], freed: ['blink'] };
  },
};
for (const [name, scenario] of Object.entries(sidebarScenarios)) {
  test(`scoped release locates the current deletion: ${name}`, async () => {
    const t = await setup(4, true);
    await t.checkpoint('base');
    const { retired, freed } = await scenario(t);
    for (const id of retired) { assert.ok(t.engine.state.tombstones.includes(id), `${id} stays retired`); await refuses(t.add(id, 'sidebar')); }
    for (const id of freed) { assert.ok(!t.engine.state.tombstones.includes(id), `${id} is freed`); await t.add(id, 'sidebar'); }
    // Full and sealed replay agree: pad to a seal, repeat the rollback in the tail.
    const { engine, host, options } = t;
    const clone = () => Object.assign(new MemoryCanvasHost(), { bundle: structuredClone(host.bundle), blobs: new Map(host.blobs) });
    const fullHost = clone(); fullHost.bundle.snapshot = null;
    const fast = await CanvasEngine.open(clone(), 'canvas-a', { ...options, lease: host.lease }), full = await CanvasEngine.open(fullHost, 'canvas-a', { ...options, lease: fullHost.lease });
    await fast.verified(); await full.verified();
    assert.equal(full.recoveryStatus!.mode, 'full');
    assert.deepEqual(fast.state, engine.state); assert.deepEqual(full.state, engine.state);
  });
}
test('scoped release agrees between a sealed snapshot and full replay when the rollback is in the tail', async () => {
  const t = await setup(4, true);
  await t.checkpoint('base');
  await t.add('tmp', 'sidebar'); await t.edit([{ op: 'remove', nodeId: 'tmp' }]); await t.restore('base');
  await t.add('tmp'); await t.edit([{ op: 'remove', nodeId: 'tmp' }]);
  await t.add('mv', 'sidebar'); await t.edit([{ op: 'move', nodeId: 'mv', parentId: 'page', beforeId: null }, { op: 'remove', nodeId: 'mv' }]);
  while (t.engine.lastSeq % 4 !== 0) await t.edit([{ op: 'setProps', nodeId: 'sidebar', set: { pad: t.engine.lastSeq }, unset: [] }]);
  await t.restore('base', 'sidebar');
  const { engine, host, options } = t;
  assert.ok(host.bundle.snapshot!.sealed && host.bundle.snapshot!.throughSeq < host.bundle.lastSeq);
  assert.deepEqual(engine.state.tombstones, ['mv', 'tmp']);
  const clone = () => Object.assign(new MemoryCanvasHost(), { bundle: structuredClone(host.bundle), blobs: new Map(host.blobs) });
  const fullHost = clone(); fullHost.bundle.snapshot = null;
  const fast = await CanvasEngine.open(clone(), 'canvas-a', { ...options, lease: host.lease }), full = await CanvasEngine.open(fullHost, 'canvas-a', { ...options, lease: fullHost.lease });
  await fast.verified(); await full.verified();
  assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(full.recoveryStatus!.mode, 'full');
  assert.deepEqual(fast.state, engine.state); assert.deepEqual(full.state, engine.state);
});

// P2-4: a retained checkpoint also names the nodes its semantic dependencies point at, though they are not in its node set.
test('a retained scoped checkpoint reserves the external node its reference points at', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base');
  await add('home');
  await add('lab', 'sidebar', { type: 'Label', props: { text: 'Home', forId: 'home' } });
  await checkpoint('side', 'sidebar');
  assert.ok(!Object.keys(engine.checkpoints.find((c: any) => c.id === 'side')!.nodes).includes('home'));
  await restore('base');
  assert.ok(engine.state.tombstones.includes('home'), 'the sidebar checkpoint still points at home');
  assert.ok(engine.state.tombstones.includes('lab'), 'and holds lab, which the restore removed');
  await refuses(add('home'));
});
test('a retained checkpoint on another branch reserves its reference targets too', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base');
  await engine.submit({ kind: 'branch.fork', eventId: 'fork-x', actorId: 'tester', branchId: 'x', label: 'x', expectedRevision: engine.state.revision } as any);
  await add('home'); await add('lab', 'sidebar', { type: 'Label', props: { text: 'Home', forId: 'home' } });
  await checkpoint('side', 'sidebar');
  await restore('base');
  await refuses(add('home'));
});
test('a reference target survives sealed-snapshot recovery of the rollback', async () => {
  const { engine, host, options, add, edit, checkpoint, restore } = await setup(4, true);
  await checkpoint('base'); await add('home'); await add('lab', 'sidebar', { type: 'Label', props: { text: 'Home', forId: 'home' } }); await checkpoint('side', 'sidebar');
  while (engine.lastSeq % 4 !== 0) await edit([{ op: 'setProps', nodeId: 'sidebar', set: { pad: engine.lastSeq }, unset: [] }]);
  await restore('base'); await add('other');
  assert.ok(host.bundle.snapshot!.sealed && host.bundle.snapshot!.throughSeq < host.bundle.lastSeq);
  const reopened = await CanvasEngine.open(Object.assign(new MemoryCanvasHost(), { bundle: structuredClone(host.bundle), blobs: new Map(host.blobs) }), 'canvas-a', { ...options, lease: host.lease });
  await reopened.verified();
  assert.equal(reopened.recoveryStatus!.mode, 'snapshot'); assert.deepEqual(reopened.state, engine.state);
  assert.ok(reopened.state.tombstones.includes('home'));
});

// P2-3: an anchor names the incarnation of the node that existed at its subjectRevision; a reborn node of the same ID is a different incarnation.
const annotate = (engine: CanvasEngine, threadId: string, nodeId: string, subjectRevision: string) =>
  engine.submit({ kind: 'annotation.create', eventId: `c-${threadId}`, actorId: 'user', threadId, nodeId, subjectRevision, text: 'Stale draft', cropHash: null } as any);
const orphans = (engine: CanvasEngine) => Object.fromEntries((engine as any).annotations.map((t: any) => [t.threadId, t.orphan]));
test('a late annotation of a released ID stays orphaned whether it arrives before or after the ID is reborn', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base'); await add('home'); const old = engine.state.revision;
  await restore('base');
  await annotate(engine, 'before', 'home', old);                         // anchor arrives while home is absent
  assert.equal(orphans(engine).before, true);
  await add('home');
  await annotate(engine, 'after', 'home', old);                          // and one that arrives after the reinsertion
  await annotate(engine, 'fresh', 'home', engine.state.revision);        // an anchor made against the reborn node
  assert.deepEqual(orphans(engine), { before: true, after: true, fresh: false });
});
test('a node that was never reborn keeps its anchors: restore reanchors a deleted node and an unrelated release changes nothing', async () => {
  const { engine, add, edit, checkpoint, restore } = await setup();
  await add('keep'); const at = engine.state.revision; await checkpoint('base');
  await annotate(engine, 'k', 'keep', at); await add('home'); await restore('base');
  await edit([{ op: 'remove', nodeId: 'keep' }]); await restore('base');
  assert.equal(orphans(engine).k, false);
});
test('frozen sent feedback cannot select a reborn node by a revision that predates it', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base'); await add('home'); const old = engine.state.revision;
  await restore('base');
  engine.freezeFeedback(old, { nodeId: 'home', subjectRevision: old }, 'revise-selection');   // home is absent now: an orphaned selection still freezes
  await add('home');
  assert.throws(() => engine.freezeFeedback(old, { nodeId: 'home', subjectRevision: old }, 'revise-selection'), /unknown feedback subject/);
  engine.freezeFeedback(engine.state.revision, { nodeId: 'home', subjectRevision: engine.state.revision }, 'revise-selection');
});
test('incarnation orphaning replays the same from a sealed snapshot and the full journal', async () => {
  const { engine, host, options, add, edit, checkpoint, restore } = await setup(4, true);
  await checkpoint('base'); await add('home'); const old = engine.state.revision; await restore('base');
  while (engine.lastSeq % 4 !== 0) await edit([{ op: 'setProps', nodeId: 'sidebar', set: { pad: engine.lastSeq }, unset: [] }]);
  await annotate(engine, 'late', 'home', old); await add('home'); await annotate(engine, 'fresh', 'home', engine.state.revision);
  assert.ok(host.bundle.snapshot!.sealed && host.bundle.snapshot!.throughSeq < host.bundle.lastSeq);
  const clone = () => Object.assign(new MemoryCanvasHost(), { bundle: structuredClone(host.bundle), blobs: new Map(host.blobs) });
  const fullHost = clone(); fullHost.bundle.snapshot = null;
  const fast = await CanvasEngine.open(clone(), 'canvas-a', { ...options, lease: host.lease }), full = await CanvasEngine.open(fullHost, 'canvas-a', { ...options, lease: fullHost.lease });
  await fast.verified(); await full.verified();
  assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(full.recoveryStatus!.mode, 'full');
  for (const e of [engine, fast, full]) assert.deepEqual(orphans(e), { late: true, fresh: false });
});

// P2-2 (ruled "Bookkeeping, not public"): history's own before/source captures reserve no IDs and are not addressable through the public checkpoint paths.
const captureId = (eventId: string, purpose = 'Before restore') => `history-${hashJson({ eventId, purpose })}`;
const internal = { code: 'checkpoint_internal' };
test('a history capture is refused by preview, inspect and export (apply cannot get a preview), and names no ID of its own', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base'); await add('home');
  const id = captureId(await restore('base'));
  await assert.rejects(engine.previewRestore({ eventId: 'peek', actorId: 't', checkpointId: id, scopeId: 'page', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'page'), statePolicy: 'preserve-compatible', insertion: null }), internal);
  await assert.rejects(engine.inspectCheckpoint(id), internal);
  await assert.rejects(engine.exportCheckpoint(id), internal);
  await assert.rejects(engine.submit({ kind: 'restore.apply', request: { eventId: 'peek', actorId: 't', checkpointId: id, scopeId: 'page', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'page'), statePolicy: 'preserve-compatible', insertion: null }, planHash: hashJson('x') } as any), { code: 'stale' });   // apply needs a preview, which is refused above
  await assert.rejects(engine.exportCheckpoint('nope'), { code: 'checkpoint_missing' });
  // Nothing public lists it.
  const listed = JSON.stringify([engine.checkpoints, engine.checkpointSummaries(), engine.history]);
  assert.ok(!listed.includes(id), 'no list, summary or history entry carries a capture ID');
  // and it reserved nothing: home was freed
  assert.ok(!engine.state.tombstones.includes('home'));
});
test('undo and history select still read their captures internally', async () => {
  const { engine, add, checkpoint, restore } = await setup();
  await checkpoint('base'); await add('home'); await restore('base');
  const request = { eventId: 'undo-1', actorId: 'tester', scopeId: 'page', direction: 'undo', targetId: null, expectedRevision: engine.state.revision, statePolicy: 'preserve-compatible', insertion: null } as any;
  const plan = await (engine as any).previewHistory(request); assert.deepEqual(plan.conflicts, []);
  await engine.submit({ kind: 'history.apply', request, planHash: plan.planHash } as any);
  assert.ok(engine.state.nodes.home, 'undo brought the abandoned node back');
});
test('a user checkpoint whose ID has the history- form is a user checkpoint, not a capture', async () => {
  const { engine, checkpoint } = await setup();
  const id = `history-${'a'.repeat(64)}`;
  await checkpoint(id);
  assert.equal((await engine.inspectCheckpoint(id) as any).checkpoint.id, id);
  assert.ok((await engine.exportCheckpoint(id).catch((e: any) => e)).code !== 'checkpoint_internal');
});

// P2-3 (restore across incarnations): the current incarnation of an ID follows what a restore, undo, history apply or adoption actually brings back.
async function twoIncarnations(adopt: boolean) {
  const t = await setup(4, true);
  await t.checkpoint('base');
  if (adopt) await t.engine.submit({ kind: 'branch.fork', eventId: 'fork-b', actorId: 'tester', branchId: 'b', label: 'b', expectedRevision: t.engine.state.revision } as any);
  await t.add('home'); const r1 = t.engine.state.revision;                      // incarnation A
  const rollbackId = await t.restore('base');                                      // rollback frees home
  await t.add('home', 'page', { props: { b: 1 } }); const r2 = t.engine.state.revision;   // incarnation B
  await annotate(t.engine, 'on-b', 'home', r2);
  const request = adopt
    ? { eventId: 'adopt-b', actorId: 'tester', scopeId: 'page', direction: 'branch', targetId: 'b', expectedRevision: t.engine.state.revision, statePolicy: 'preserve-compatible', insertion: null }
    : { eventId: 'undo-1', actorId: 'tester', scopeId: 'page', direction: 'undo', targetId: rollbackId, expectedRevision: t.engine.state.revision, statePolicy: 'preserve-compatible', insertion: null };
  const plan = await (t.engine as any).previewHistory(request); assert.deepEqual(plan.conflicts, []);
  await t.engine.submit({ kind: 'history.apply', request, planHash: plan.planHash } as any);
  return { ...t, r1, r2 };
}
for (const adopt of [false, true]) {
  test(`restoring incarnation A over B moves the anchors with it (${adopt ? 'branch adoption' : 'undo'})`, async () => {
    const t = await twoIncarnations(adopt);
    assert.deepEqual(t.engine.state.nodes.home.props, {}, 'A is back');
    await annotate(t.engine, 'on-a', 'home', t.r1);                                // a late comment of the restored incarnation
    assert.deepEqual(orphans(t.engine), { 'on-b': true, 'on-a': false });
    assert.throws(() => t.engine.freezeFeedback(t.r2, { nodeId: 'home', subjectRevision: t.r2 }, 'revise-selection'), /unknown feedback subject/);
    t.engine.freezeFeedback(t.r1, { nodeId: 'home', subjectRevision: t.r1 }, 'revise-selection');
    // Live, sealed-snapshot and full-journal state agree.
    while (t.engine.lastSeq % 4 !== 0) await t.edit([{ op: 'setProps', nodeId: 'sidebar', set: { pad: t.engine.lastSeq }, unset: [] }]);
    const clone = () => Object.assign(new MemoryCanvasHost(), { bundle: structuredClone(t.host.bundle), blobs: new Map(t.host.blobs) });
    const fullHost = clone(); fullHost.bundle.snapshot = null;
    const fast = await CanvasEngine.open(clone(), 'canvas-a', { ...t.options, lease: t.host.lease }), full = await CanvasEngine.open(fullHost, 'canvas-a', { ...t.options, lease: fullHost.lease });
    await fast.verified(); await full.verified();
    assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(full.recoveryStatus!.mode, 'full');
    for (const e of [fast, full]) assert.deepEqual(orphans(e), { 'on-b': true, 'on-a': false });
    for (const e of [fast, full]) assert.throws(() => e.freezeFeedback(t.r2, { nodeId: 'home', subjectRevision: t.r2 }, 'revise-selection'), /unknown feedback subject/);
  });
}
