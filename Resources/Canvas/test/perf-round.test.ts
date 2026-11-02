import test from 'node:test';
import assert from 'node:assert/strict';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { setPropsCommand } from './fixtures/page.ts';
import { bigDocument } from './fixtures/big.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import { perfStats, resetPerfStats } from '../src/engine/stats.ts';
const SESSION = { sessionId: 'session-a' };
async function engineOn(host: MemoryCanvasHost, doc = bigDocument(1000), snapshotEvery = 1_000_000) {
  host.seed(doc);
  return CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: doc, ...SESSION, snapshotEvery });
}
const edit = (e: CanvasEngine, i: number) => ({ ...setPropsCommand(e.state, 'n0_0', { text: `v${i}` }), eventId: `ev${i}`, transactionId: `tx${i}` });

test('perf round: a submit at 1,000 nodes does no whole-document validation or hashing', async () => {
  const host = new MemoryCanvasHost(), e = await engineOn(host);
  await e.submit(edit(e, 0));                       // warm: the first reduce adopts the initial state
  resetPerfStats();
  await e.submit(edit(e, 1));
  // A setProps on a depth-3 leaf changes three nodes on its ancestor path. The tree hash is asked for the new tree twice
  // (revision, revision list) and for each checkpointed scope; none of that may re-encode untouched subtrees.
  assert.ok(perfStats.scopeNodesEncoded <= 3 * 4, `encoded ${perfStats.scopeNodesEncoded} nodes for one leaf edit`);
  assert.ok(perfStats.validateDocument <= 1, `ran validateDocument ${perfStats.validateDocument} times for one command`);
});

test('perf round: recovery from a sealed snapshot reduces only the events after it', async () => {
  const host = new MemoryCanvasHost(); host.sealSnapshots = true;
  const doc = bigDocument(100), e = await engineOn(host, doc, 30);
  for (let i = 0; i < 65; i++) await e.submit(edit(e, i));      // snapshots at seq 30 and 60; head 65
  assert.equal(host.bundle.snapshot!.throughSeq, 60); assert.equal(host.bundle.snapshot!.sealed, true);
  const before = e.state;
  resetPerfStats();
  await e.recover();
  assert.deepEqual(e.state, before); assert.equal(e.lastSeq, 65);
  assert.equal(perfStats.reduce, 5, `recovery reduced ${perfStats.reduce} events; only the 5 after the snapshot should be`);
});
