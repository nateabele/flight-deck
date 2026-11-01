// Fix round 1 (whole-branch review I1): recovery is its own lifecycle, and ordinary commands do not replay history.
// Driven through the production engine, the real bridge codec and the real native bridge/SQLite (test/fixtures/native-host.ts).
//
// "Work" is counted with structuredClone, which every reduction of a document performs once: it is the unit of
// replay cost that does not depend on the machine, so a regression back to a replay per command or a second full
// pass at open shows up as a count, not as a flaky timing.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson } from '../src/engine/hash.ts';
import { createDocument } from '../src/engine/model.ts';
import type { DocumentState, EngineCommand } from '../src/engine/protocol.ts';
import { NativeHostProcess, nativeHostAvailable } from '../test/fixtures/native-host.ts';

const skip = nativeHostAvailable ? false : 'native host not built (scripts/build-canvas-native-host.sh)';
const initial = (): DocumentState => createDocument('document-a');
const options = (native: NativeHostProcess) => ({ lease: native.lease, initial: initial(), sessionId: 'session-a' });
async function counting<T>(work: () => Promise<T>): Promise<{ result: T; clones: number }> {
  const original = globalThis.structuredClone; let clones = 0;
  globalThis.structuredClone = ((value: unknown, opts?: StructuredSerializeOptions) => { clones++; return original(value, opts); }) as typeof structuredClone;
  try { return { result: await work(), clones }; } finally { globalThis.structuredClone = original; }
}
const leaves = (state: DocumentState, count: number): EngineCommand => ({ eventId: 'leaves', actorId: 'actor', scopeId: state.rootId, branchId: state.branchId, baseRevision: state.revision, transactionId: 'tx-leaves',
  operations: Array.from({ length: count }, (_, i) => ({ op: 'insert' as const, parentId: state.rootId, beforeId: null, node: { id: `leaf-${i}`, type: 'text', props: { text: `leaf ${i}` }, children: [] } })) });
const edit = (engine: CanvasEngine, n: number): EngineCommand => { const state = engine.state; return { eventId: `edit-${n}`, actorId: 'actor', scopeId: 'leaf-0', branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${n}`, operations: [{ op: 'text', nodeId: 'leaf-0', text: `edit ${n}` }] }; };
const checkpoint = (engine: CanvasEngine, id: string): EngineCommand => ({ kind: 'checkpoint.create', eventId: `cp-${id}`, actorId: 'actor', checkpointId: id, scopeId: engine.state.rootId, expectedRevision: engine.state.revision, label: id, parentCheckpointId: null, capture: null });
const comment = (engine: CanvasEngine, id: string): EngineCommand => ({ kind: 'annotation.create', eventId: `note-${id}`, actorId: 'user', threadId: id, nodeId: 'leaf-1', subjectRevision: engine.state.revision, text: 'narrower', cropHash: null });

async function history(native: NativeHostProcess, edits: number) {
  const engine = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
  await engine.submit(leaves(engine.state, 40));
  for (let n = 1; n <= edits; n++) await engine.submit(edit(engine, n));
  return engine;
}

test('I1: a checkpoint, a comment and an edit cost the same however long the history is (no replay from genesis per command)', { skip, timeout: 600_000 }, async () => {
  const costs: Record<number, number[]> = {};
  for (const edits of [20, 160]) {
    const native = new NativeHostProcess(); await native.open();
    try {
      const engine = await history(native, edits);
      const cp = await counting(() => engine.submit(checkpoint(engine, `c${edits}`)));
      const note = await counting(() => engine.submit(comment(engine, `t${edits}`)));
      const plain = await counting(() => engine.submit(edit(engine, 10_000 + edits)));
      costs[edits] = [cp.clones, note.clones, plain.clones];
    } finally { native.close(); }
  }
  console.log(`structuredClone reductions per command [checkpoint, comment, edit]: 20 events ${JSON.stringify(costs[20])}, 160 events ${JSON.stringify(costs[160])}`);
  for (const [i, what] of ['checkpoint', 'comment', 'edit'].entries())
    assert.ok(costs[160][i] <= costs[20][i] + 4, `${what}: ${costs[20][i]} reductions at 20 events of history but ${costs[160][i]} at 160`);
});

test('I1: opening a canvas replays its stored journal once (not the snapshot prefix, then everything, then again on reload)', { skip, timeout: 600_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const engine = await history(native, 230);
    assert.equal((await native.stats()).snapshot, 200, 'a snapshot exists below the head, so the old path replayed prefix and whole');
    await native.replaceLease();
    const { result: reopened, clones } = await counting(() => CanvasEngine.open(native.host(), 'canvas-a', options(native)));
    console.log(`open of 231 events: ${clones} structuredClone reductions`);
    assert.equal(reopened.lastSeq, 231); assert.equal(hashJson(reopened.state), hashJson(engine.state));
    // One reduction per event is the floor (each parses and clones the document once more); the old path did about three passes.
    assert.ok(clones <= 231 * 1.5, `open cloned the document ${clones} times for 231 events`);
  } finally { native.close(); }
});
