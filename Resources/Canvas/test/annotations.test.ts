import test from 'node:test';
import assert from 'node:assert/strict';
import { setup, checkpoint, request } from './checkpoints.test.ts';
import { hashJson } from '../src/engine/hash.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import { setPropsCommand } from './fixtures/page.ts';
const create = (engine: CanvasEngine, extra = {}) => ({ kind: 'annotation.create', eventId: 'comment-1', actorId: 'user', threadId: 'thread-1', nodeId: 'sidebar', subjectRevision: engine.state.revision, text: 'Widen this', cropHash: null, ...extra });
const threads = (engine: CanvasEngine): any[] => (engine as any).annotations;
test('comments advance seq only, retain original rendered revision after unrelated edits, and derive public fallback', async () => {
  const { engine } = await setup(); const command = create(engine), seq = engine.lastSeq;
  await engine.submit(setPropsCommand(engine.state, 'search', { placeholder: 'later' }));
  const revision = engine.state.revision;
  await engine.submit(command as any);
  assert.equal(engine.lastSeq, seq + 2); assert.equal(engine.state.revision, revision);
  assert.equal(threads(engine)[0].subjectRevision, command.subjectRevision);
  assert.deepEqual(threads(engine)[0].fallback.ancestry, ['page']);
  assert.equal(threads(engine)[0].fallback.cropHash, null);
});
test('reply resolve reopen preserve thread and immutable anchor, with original command dedup across snapshot and journal', async () => {
  const { engine, host, options } = await setup(2); const c = create(engine); await engine.submit(c as any);
  await engine.submit({ kind: 'annotation.reply', eventId: 'reply', actorId: 'user', threadId: c.threadId, text: 'Keep the icon' } as any);
  await engine.submit({ kind: 'annotation.resolve', eventId: 'resolve', actorId: 'user', threadId: c.threadId } as any);
  await engine.submit({ kind: 'annotation.reopen', eventId: 'reopen', actorId: 'user', threadId: c.threadId } as any);
  assert.equal(threads(engine)[0].status, 'open'); assert.equal(threads(engine)[0].replies[0].text, 'Keep the icon');
  const reopened = await CanvasEngine.open(host, 'canvas-a', options);
  assert.deepEqual(threads(reopened), threads(engine)); assert.equal((await reopened.submit(c as any)).duplicate, true);
  host.bundle.snapshot = null;
  const journal = await CanvasEngine.open(host, 'canvas-a', options); assert.deepEqual(threads(journal), threads(engine));
});
test('deleted anchor is orphan, lookalike never inherits, same identity restored reanchors', async () => {
  const { engine } = await setup(); await engine.submit(checkpoint(engine, 'C1'));
  await engine.submit(create(engine) as any);
  const s = engine.state;
  await engine.submit({ eventId: 'delete', actorId: 'a', transactionId: 'delete', scopeId: 'page', branchId: s.branchId, baseRevision: s.revision, operations: [{ op: 'remove', nodeId: 'sidebar' }, { op: 'insert', parentId: 'page', beforeId: null, node: { id: 'lookalike', type: 'section', props: { title: 'Sidebar' }, children: [] } }] });
  assert.equal(threads(engine)[0].orphan, true); assert.equal(threads(engine)[0].nodeId, 'sidebar');
  const r = { eventId: 'restore', actorId: 'user', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: engine.state.revision, expectedScopeHash: hashJson(null), statePolicy: 'preserve-compatible' as const, insertion: { parentId: 'page', beforeId: null } };
  const plan = await engine.previewRestore(r); await engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash });
  assert.equal(threads(engine)[0].orphan, false); assert.equal(threads(engine).length, 1);
});
test('displayed deleted node can receive historical comment; nonexistent revision or node refused', async () => {
  const { engine } = await setup(); const c = create(engine); const s = engine.state;
  await engine.submit({ eventId: 'delete', actorId: 'a', transactionId: 'delete', scopeId: 'page', branchId: s.branchId, baseRevision: s.revision, operations: [{ op: 'remove', nodeId: 'sidebar' }] });
  await engine.submit(c as any); assert.equal(threads(engine)[0].orphan, true);
  await assert.rejects(engine.submit(create(engine, { eventId: 'bad', threadId: 'bad', subjectRevision: 'authored-but-not-real' }) as any));
});
test('storage refusal never publishes feedback and queued inputs are cloned', async () => {
  const { engine, host } = await setup(); const c = create(engine); host.failNextAppend('disk'); const seq = engine.lastSeq;
  await assert.rejects(engine.submit(c as any)); assert.equal(engine.lastSeq, seq); assert.deepEqual(threads(engine), []);
  const p = engine.submit(c as any); c.text = 'mutated'; await p; assert.equal(threads(engine)[0].text, 'Widen this');
});
test('comment lost acknowledgment retry retains original anchor after newer authored state', async () => {
  const { engine, host } = await setup(); const c = create(engine); host.loseAck = true;
  await assert.rejects(engine.submit(c as any), /ack-lost/); await engine.recover();
  await engine.submit(setPropsCommand(engine.state, 'search', { placeholder: 'newer' }));
  assert.equal((await engine.submit(c as any)).duplicate, true); assert.equal(threads(engine).length, 1);
});

test('bounded authored fallback never splits Unicode before native canonical transport', async () => {
  const { engine } = await setup();
  await engine.submit(setPropsCommand(engine.state, 'search', { placeholder: 'a'.repeat(1023) + '😀' }));
  await engine.submit(create(engine, { nodeId: 'search' }) as any);
  const label = threads(engine)[0].fallback.label;
  assert.ok(label.length <= 1024);
  assert.equal(new TextDecoder().decode(new TextEncoder().encode(label)), label);
});
