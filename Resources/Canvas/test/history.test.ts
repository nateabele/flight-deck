import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
import { readFileSync } from 'node:fs';

async function setup(snapshotEvery = 2) {
  const host = new MemoryCanvasHost();
  const options = { lease: host.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  return { engine, host, options };
}
async function cp(e: CanvasEngine, id: string, scopeId = 'page', parentCheckpointId: string | null = null) {
  await e.submit({ kind: 'checkpoint.create', eventId: `cp-${id}`, actorId: 'a', checkpointId: id, scopeId, expectedRevision: e.state.revision, label: id, parentCheckpointId, capture: null });
}
async function edit(e: CanvasEngine, id: string, width: number, sibling = false) {
  const c = setPropsCommand(e.state, 'sidebar', { width }); c.eventId = id;
  if (sibling) { c.scopeId = 'page'; c.operations.push({ op: 'text', nodeId: 'main', text: 'retained sibling' }); }
  await e.submit(c);
}
function intent(e: CanvasEngine, direction: string, eventId: string, targetId: string | null = null, scopeId = 'sidebar') {
  return { eventId, actorId: 'a', scopeId, direction, targetId, expectedRevision: e.state.revision, statePolicy: 'preserve-compatible', insertion: null } as any;
}
async function apply(e: CanvasEngine, direction: string, id: string, target: string | null = null) {
  const request = intent(e, direction, id, target);
  const plan = await (e as any).previewHistory(request);
  assert.deepEqual(plan.conflicts, []);
  const command = { kind: 'history.apply', request, planHash: plan.planHash } as any;
  await e.submit(command); return command;
}
test('C1 → C2 → back → forward → edit-from-old retains sibling, tips and explicit fork choices', async () => {
  const { engine: e } = await setup();
  await cp(e, 'C1'); await edit(e, 'wide', 320, true); await cp(e, 'C2');
  const originalTip = e.state.revision, manifest = structuredClone(e.checkpoints[0]);
  await apply(e, 'back', 'back');
  assert.equal(e.state.nodes.sidebar.props.width, 160);
  assert.equal(e.state.nodes.main.props.text, 'retained sibling');
  assert.notEqual(e.state.branchId, 'main');
  assert.equal(e.historyView('sidebar').mixedProvenance, true);
  assert.equal((e as any).historyView('sidebar').branches.find((b: any) => b.id === 'main').tipRevision, originalTip);
  await apply(e, 'forward', 'forward'); assert.equal(e.state.nodes.sidebar.props.width, 320);
  await apply(e, 'back', 'back-again');
  const restoredBranch = e.state.branchId;
  await edit(e, 'alternate', 240); assert.notEqual(e.state.branchId, restoredBranch);
  await cp(e, 'C3', 'sidebar', 'C1');
  await apply(e, 'select', 'select-old', 'C1');
  await assert.rejects((e as any).previewHistory(intent(e, 'forward', 'ambiguous')), /lineage/i);
  const choices = (e as any).historyView('sidebar').forward;
  assert.equal(choices.length, 2);
  await apply(e, 'forward', 'explicit', choices.find((c: any) => c.checkpointId === 'C2').id);
  assert.equal(e.state.nodes.sidebar.props.width, 320);
  assert.deepEqual(e.checkpoints.find(c => c.id === 'C1'), manifest);
});
test('restore undo, interrupted append, original duplicate, branch fork and exact snapshot/journal restart', async () => {
  const { engine: e, host, options } = await setup(1);
  await cp(e, 'C1'); await edit(e, 'wide', 320, true); await cp(e, 'C2');
  const request = intent(e, 'back', 'restore'); const plan = await (e as any).previewHistory(request);
  const command = { kind: 'history.apply', request, planHash: plan.planHash } as any;
  const before = e.state; host.failNextAppend('interrupted');
  await assert.rejects(e.submit(command), /interrupted/); assert.deepEqual(e.state, before);
  host.loseAck = true; await assert.rejects(e.submit(command), /ack-lost/);
  const recovered = await CanvasEngine.open(host, 'canvas-a', options);
  assert.equal((await recovered.submit(command)).duplicate, true);
  assert.equal(recovered.state.nodes.sidebar.props.width, 160);
  await apply(recovered, 'undo', 'undo');
  assert.equal(recovered.state.nodes.sidebar.props.width, 320);
  assert.equal(recovered.state.nodes.main.props.text, 'retained sibling');
  await recovered.submit({ kind: 'branch.fork', eventId: 'fork', actorId: 'a', branchId: 'named', label: 'Named fork', expectedRevision: recovered.state.revision } as any);
  assert.equal(recovered.state.branchId, 'named');
  for (const snapshots of [true, false]) {
    if (!snapshots) host.bundle.snapshot = null;
    const restart = await CanvasEngine.open(host, 'canvas-a', options);
    assert.deepEqual(restart.state, recovered.state);
    assert.deepEqual((restart as any).historyView('sidebar'), (recovered as any).historyView('sidebar'));
    assert.equal((await restart.submit(command)).duplicate, true);
    assert.equal(host.receipts.size, 0);
  }
});
test('evicted comparison is explicitly stale and commit rechecks the selected scope', async () => {
  const { engine: e } = await setup(); await cp(e, 'C1'); await edit(e, 'wide', 320); await cp(e, 'C2');
  const request = intent(e, 'back', 'first'), first = await (e as any).previewHistory(request);
  for (let i = 0; i < 80; i++) await (e as any).previewHistory(intent(e, 'back', `scrub-${i}`));
  await assert.rejects(e.submit({ kind: 'history.apply', request, planHash: first.planHash } as any), /expired|stale|refresh/i);
  const r = intent(e, 'back', 'stale'), p = await (e as any).previewHistory(r);
  await edit(e, 'concurrent', 400);
  await assert.rejects(e.submit({ kind: 'history.apply', request: r, planHash: p.planHash } as any), /stale|changed/i);
  assert.equal(e.state.nodes.sidebar.props.width, 400);
});
test('lost native acknowledgment retries original intent before fresh renderer preflight', async () => {
  const host = new MemoryCanvasHost(); let refuse = false;
  const e = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: pageFixture(), sessionId: 'session-a', preflight: () => { if (refuse) throw new Error('new IME/dirty state'); } });
  await cp(e, 'C1'); await edit(e, 'wide', 320); await cp(e, 'C2');
  const request = intent(e, 'back', 'lost'), plan = await (e as any).previewHistory(request);
  const command = { kind: 'history.apply', request, planHash: plan.planHash } as any;
  host.loseAck = true; await assert.rejects(e.submit(command), /ack-lost/); refuse = true;
  assert.equal((await e.submit(command)).duplicate, true);
  assert.equal(e.state.nodes.sidebar.props.width, 160);
});
test('branch tip comparison is read-only, can adopt one scope, and keeps every original branch tip', async () => {
  const { engine: e, host, options } = await setup();
  await cp(e, 'C1'); await edit(e, 'wide', 320, true); await cp(e, 'C2');
  const mainTip = e.state.revision;
  await apply(e, 'back', 'back'); await edit(e, 'alternate', 240);
  const before = e.state, seq = e.lastSeq, blobCount = host.blobs.size;
  const request = intent(e, 'branch', 'switch', 'main');
  const plan = await e.previewHistory(request);
  assert.deepEqual(plan.conflicts, []);
  assert.deepEqual(e.state, before); assert.equal(e.lastSeq, seq); assert.equal(host.blobs.size, blobCount);
  await e.submit({ kind: 'history.apply', request, planHash: plan.planHash });
  assert.equal(e.state.nodes.sidebar.props.width, 320);
  assert.equal(e.state.nodes.main.props.text, 'retained sibling');
  assert.equal(e.historyView('sidebar').branches.find(b => b.id === 'main')?.tipRevision, mainTip);
  assert.deepEqual((await CanvasEngine.open(host, 'canvas-a', options)).state, e.state);
});
test('an edit from old history is a forward lineage before another named checkpoint', async () => {
  const { engine: e } = await setup();
  await cp(e, 'C1'); await edit(e, 'wide', 320); await cp(e, 'C2');
  await apply(e, 'back', 'back'); await edit(e, 'alternate', 240);
  await apply(e, 'select', 'old', 'C1');
  await assert.rejects(e.previewHistory(intent(e, 'forward', 'ambiguous')), /lineage/i);
  const alternate = e.historyView('sidebar').forward.find(entry => entry.label.includes('alternate'));
  assert.ok(alternate);
  await apply(e, 'forward', 'choose-alternate', alternate.id);
  assert.equal(e.state.nodes.sidebar.props.width, 240);
});
test('undo preserves later sibling edits and deleted scope restore/undo never resurrects an ancestor', async () => {
  const { engine: e, host, options } = await setup(); await cp(e, 'C1');
  const remove = setPropsCommand(e.state, 'sidebar', {}); remove.eventId = 'delete'; remove.scopeId = 'page'; remove.operations = [{ op: 'remove', nodeId: 'sidebar' }];
  await e.submit(remove);
  assert.equal(e.historyScopes.includes('sidebar'), true);
  const missing = intent(e, 'select', 'missing', 'C1');
  assert.ok((await e.previewHistory(missing)).conflicts.some(c => c.code === 'missing-parent'));
  const request = { ...intent(e, 'select', 'insert', 'C1'), insertion: { parentId: 'page', beforeId: 'main' } };
  const plan = await e.previewHistory(request); assert.deepEqual(plan.conflicts, []);
  await e.submit({ kind: 'history.apply', request, planHash: plan.planHash });
  const sibling = setPropsCommand(e.state, 'main', {}); sibling.eventId = 'sibling'; sibling.operations = [{ op: 'text', nodeId: 'main', text: 'latest sibling' }];
  await e.submit(sibling); await apply(e, 'undo', 'undo-delete');
  assert.equal(e.state.nodes.sidebar, undefined); assert.equal(e.state.nodes.main.props.text, 'latest sibling');
  assert.deepEqual((await CanvasEngine.open(host, 'canvas-a', options)).state, e.state);
});
test('snapshot branch provenance is validated beyond its materialized state hash', async () => {
  const { engine: e, host, options } = await setup(1); await cp(e, 'C1'); await edit(e, 'wide', 320); await cp(e, 'C2'); await apply(e, 'back', 'back');
  const snapshot = JSON.parse(new TextDecoder().decode(await host.getBlob('canvas-a', host.bundle.snapshot!.ref.hash)));
  snapshot.events.at(-1).payload.branch.parentBranchId = 'invented';
  host.bundle.snapshot!.ref.hash = await host.putBlob('canvas-a', new TextEncoder().encode(JSON.stringify(snapshot)));
  await assert.rejects(CanvasEngine.open(host, 'canvas-a', options), /branch|plan|hash/i);
});
test('journal-only recovery rejects stripped modern restore branch provenance', async () => {
  const { engine: e, host, options } = await setup(); await cp(e, 'C1'); await edit(e, 'wide', 320);
  const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: e.state.revision,
    expectedScopeHash: (await e.previewHistory(intent(e, 'select', 'compare', 'C1'))).beforeHash, statePolicy: 'preserve-compatible' as const, insertion: null };
  const plan = await e.previewRestore(request); await e.submit({ kind: 'restore.apply', request, planHash: plan.planHash });
  delete (host.bundle.events.at(-1)!.body as any).payload.lineage; host.bundle.snapshot = null;
  await assert.rejects(CanvasEngine.open(host, 'canvas-a', options), /hash|branch|revision/i);
});
test('journal-only recovery rejects an explicit fork with mismatched envelope scope', async () => {
  const { engine: e, host, options } = await setup();
  await e.submit({ kind: 'branch.fork', eventId: 'fork', actorId: 'a', branchId: 'named', label: 'Named', expectedRevision: e.state.revision });
  (host.bundle.events.at(-1)!.body as any).scopeId = 'invented'; host.bundle.snapshot = null;
  await assert.rejects(CanvasEngine.open(host, 'canvas-a', options), { code: 'branch' });
});
test('journal-only recovery rejects stripped edit fork and logical lineage metadata', async () => {
  const { engine: e, host, options } = await setup(); await cp(e, 'C1'); await edit(e, 'wide', 320); await cp(e, 'C2');
  await apply(e, 'back', 'back'); await edit(e, 'alternate', 240);
  const event = host.bundle.events.at(-1)!.body as any;
  delete event.fork; delete event.scopedEdits; delete event.lineageVersion; host.bundle.snapshot = null;
  await assert.rejects(CanvasEngine.open(host, 'canvas-a', options), /hash|branch|revision/i);
});
test('R1 sibling interleaving retains both scoped forward choices across snapshot and journal restart', async () => {
  for (const useSnapshot of [true, false]) {
    const { engine: e, host, options } = await setup(1);
    await cp(e, 'C1'); await edit(e, 'wide', 320); await cp(e, 'C2');
    const originalTip = e.state.revision, ancestor = structuredClone(e.checkpoints[0]);
    await apply(e, 'back', 'back');
    const sibling = setPropsCommand(e.state, 'main', {}); sibling.eventId = 'main-only';
    sibling.operations = [{ op: 'text', nodeId: 'main', text: 'intervening sibling' }]; await e.submit(sibling);
    await edit(e, 'alternate-after-sibling', 240);
    await apply(e, 'select', 'select-C1', 'C1');
    const choices = e.historyView('sidebar').forward;
    assert.equal(choices.length, 2, 'sibling edit must not consume the sidebar lineage');
    const alternate = choices.find(c => c.label.includes('alternate-after-sibling'))!;
    const c2 = choices.find(c => c.checkpointId === 'C2')!;
    assert.ok(alternate); assert.ok(c2);
    await assert.rejects(e.previewHistory(intent(e, 'forward', 'ambiguous')), { code: 'lineage-required' });
    if (!useSnapshot) host.bundle.snapshot = null;
    const restarted = await CanvasEngine.open(host, 'canvas-a', options);
    assert.deepEqual(restarted.historyView('sidebar').forward, choices);
    await assert.rejects(restarted.previewHistory(intent(restarted, 'forward', 'ambiguous-restart')), { code: 'lineage-required' });
    await apply(restarted, 'forward', 'choose-240', alternate.id);
    assert.equal(restarted.state.nodes.sidebar.props.width, 240);
    await apply(restarted, 'select', 'select-old-again', 'C1');
    await apply(restarted, 'forward', 'choose-C2', c2.id);
    assert.equal(restarted.state.nodes.sidebar.props.width, 320);
    assert.equal(restarted.state.nodes.main.props.text, 'intervening sibling');
    assert.equal(restarted.historyView('sidebar').branches.find(b => b.id === 'main')?.tipRevision, originalTip);
    assert.deepEqual(restarted.checkpoints[0], ancestor); assert.equal(host.receipts.size, 0);
  }
});
test('R1 v1 interleaved records retain original hashes and cursors with snapshot or journal recovery', async () => {
  const fixture = JSON.parse(readFileSync(new URL('./fixtures/history-v1-interleaved.json', import.meta.url), 'utf8'));
  assert.equal(fixture.producerCommit, '8ab02e970cf9461a05f6ad3f128614022676383d');
  for (const useSnapshot of [true, false]) {
    const host = new MemoryCanvasHost(); host.bundle = structuredClone(fixture.bundle);
    if (!useSnapshot) host.bundle.snapshot = null;
    for (const [hash, bytes] of Object.entries(fixture.blobs)) host.blobs.set(hash, new Uint8Array(Buffer.from(bytes as string, 'base64')));
    const e = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: fixture.initial, sessionId: 'session-a' });
    assert.deepEqual(e.state, fixture.expectedState);
    assert.deepEqual(e.historyView('sidebar'), fixture.expectedHistory);
    assert.deepEqual(host.bundle.events, fixture.bundle.events);
  }
});
