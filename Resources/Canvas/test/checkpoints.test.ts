import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashScope } from '../src/engine/hash.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';

export async function setup(snapshotEvery = 100) {
  const host = new MemoryCanvasHost(), initial = pageFixture();
  const options = { lease: host.lease, initial, sessionId: 'session-a', snapshotEvery };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  return { host, engine, options };
}
export function checkpoint(engine: CanvasEngine, id: string, scopeId = 'page', parentCheckpointId: string | null = null) {
  return { kind: 'checkpoint.create' as const, eventId: `cp-${id}`, actorId: 'tester', checkpointId: id, scopeId,
    expectedRevision: engine.state.revision, label: id, parentCheckpointId, capture: null };
}
export function request(engine: CanvasEngine, checkpointId: string, scopeId = 'sidebar', eventId = 'restore-1') {
  return { eventId, actorId: 'tester', checkpointId, scopeId, expectedRevision: engine.state.revision,
    expectedScopeHash: hashScope(engine.state, scopeId), statePolicy: 'preserve-compatible' as const, insertion: null };
}
test('document checkpoint supplies sidebar; restore preserves main and every newer checkpoint', async () => {
  const { engine, host, options } = await setup(2);
  await engine.submit(checkpoint(engine, 'C1'));
  const edit = setPropsCommand(engine.state, 'sidebar', { width: 320 }); edit.eventId = 'edit'; edit.scopeId = 'page';
  edit.operations.push({ op: 'setProps', nodeId: 'search', set: { placeholder: 'C2' }, unset: [] }, { op: 'text', nodeId: 'main', text: 'Main C2' });
  await engine.submit(edit);
  await engine.submit(checkpoint(engine, 'C2'));
  const r = request(engine, 'C1'); const plan = await engine.previewRestore(r);
  assert.deepEqual(plan.conflicts, []);
  const command = { kind: 'restore.apply' as const, request: r, planHash: plan.planHash };
  await engine.submit(command);
  assert.equal(engine.state.nodes.sidebar.props.width, 160);
  assert.deepEqual(engine.state.nodes.search.props, {});
  assert.equal(engine.state.nodes.main.props.text, 'Main C2');
  assert.equal(engine.checkpoints.length, 2);
  assert.equal(engine.history.at(-1)?.sourceCheckpointId, 'C1');
  for (const useSnapshot of [true, false]) {
    if (!useSnapshot) host.bundle.snapshot = null;
    const recovered = await CanvasEngine.open(host, 'canvas-a', options);
    assert.deepEqual(recovered.state, engine.state);
    assert.equal((await recovered.submit(command)).duplicate, true);
    assert.equal((await recovered.previewRestore(request(recovered, 'C2'))).conflicts.length, 0);
  }
});
test('queued submissions snapshot nested JSON before the caller mutates it', async () => {
  const { engine, host } = await setup();
  const command = setPropsCommand(engine.state, 'sidebar', { nested: { value: 'original' } });
  const submitted = engine.submit(command);
  (command.operations[0] as any).set.nested.value = 'mutated';
  await submitted;
  assert.deepEqual(engine.state.nodes.sidebar.props.nested, { value: 'original' });
  assert.equal((host.bundle.events[0].body as any).payload.operations[0].set.nested.value, 'original');
});
