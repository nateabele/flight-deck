import test from 'node:test';
import assert from 'node:assert/strict';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { bigDocument } from './fixtures/big.ts';
import { setPropsCommand } from './fixtures/page.ts';
import { oracleHashScope, oracleReduce } from './fixtures/oracle.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashScope } from '../src/engine/hash.ts';
import { buildParents, trustOf } from '../src/engine/tree.ts';
// The preview reports the revision it shows, and the shell asks the engine what to draw to catch up from it. Only committed history may answer: a revision the
// journal never had (an unanswered query, a candidate whose append failed, garbage) is refused, never invented, and nothing about a candidate leaks into the
// replayer's index, its keyframes, the parent index or the hash caches.
async function engine(snapshotEvery = 7) {
  const host = new MemoryCanvasHost(), doc = bigDocument(60, 6); host.seed(doc);
  const e = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: doc, sessionId: 'session-a', snapshotEvery });
  return { host, e, doc };
}
const edit = (e: CanvasEngine, id: string, text: string) => ({ ...setPropsCommand({ branchId: e.head.branchId, revision: e.head.revision } as never, 'n0_0', { text }), eventId: id, transactionId: `t-${id}` });
const refused = (work: () => unknown) => assert.throws(work, (error: any) => error.code === 'revision' && /not in committed history/.test(error.message));
test('a revision the journal never had is refused by presentationUpdates, whatever it looks like', async () => {
  const { e } = await engine();
  for (let i = 0; i < 20; i++) await e.submit(edit(e, `e${i}`, `v${i}`));
  for (const bogus of [undefined, '', 'main', '0'.repeat(64), 'f'.repeat(64), `${e.head.revision}x`] as never[]) refused(() => e.presentationUpdates(bogus));
  assert.deepEqual(e.presentationUpdates(null).map(u => u.state.revision), [e.head.revision], 'only "nothing shown yet" means the head');
  assert.deepEqual(e.presentationUpdates(e.head.revision), [], 'a preview already at the head has nothing to catch up');
});
test('a candidate whose append failed is not history: its revision is refused, the indexes do not hold it, and a retry makes it real', async () => {
  const { host, e } = await engine();
  for (let i = 0; i < 12; i++) await e.submit(edit(e, `e${i}`, `v${i}`));
  const headBefore = e.head.revision, seqBefore = e.lastSeq, replayer = (e as any).replayer;
  const indexBefore = new Set<string>(replayer.index.keys()), keyframesBefore = [...replayer.keyframes.keys()];
  const command = edit(e, 'doomed', 'never committed');
  const candidate = oracleReduce(e.state, command).revision;            // the revision the failed append would have produced
  host.failNextAppend('storage refused');
  await assert.rejects(e.submit(command), /storage refused/);
  const after = (e as any).replayer;
  assert.equal(e.head.revision, headBefore); assert.equal(e.lastSeq, seqBefore);
  refused(() => e.presentationUpdates(candidate));
  assert.equal(after.after(candidate), undefined, 'replayer.after walks only committed events');
  assert.equal(after.stateAt(candidate), undefined);
  assert.equal(after.index.has(candidate), false, 'the replayer index does not hold the candidate');
  assert.deepEqual([...after.index.keys()].sort(), [...indexBefore].sort());
  assert.deepEqual([...after.keyframes.keys()], keyframesBefore, 'no keyframe was taken for it');
  for (const state of after.keyframes.values()) assert.notEqual(state.revision, candidate);
  // The caches of the committed state are those of the committed state: parent index and every hash match a fresh computation, and none names the candidate.
  const head = (e as any).current.state, trust = trustOf(head)!;
  assert.deepEqual([...trust.index.parents].sort(), [...buildParents(head.nodes)].sort());
  for (const id of Object.keys(head.nodes)) assert.equal(hashScope(head, id), oracleHashScope(head, id));
  assert.equal(head.nodes.n0_0.props.text, 'v11');
  // The retry commits it, and only then is it history.
  await e.submit(command);
  assert.equal(e.head.revision, candidate);
  assert.deepEqual(e.presentationUpdates(headBefore).map(u => u.state.revision), [candidate]);
});
test('after() walks committed events only, from the last time the document was at the revision, and a lagging preview catches up exactly', async () => {
  const { e } = await engine();
  const seen: string[] = [e.head.revision];
  for (let i = 0; i < 40; i++) {
    if (i % 9 === 8) await e.submit({ kind: 'checkpoint.create', eventId: `cp${i}`, actorId: 'p', checkpointId: `cp${i}`, scopeId: 'page', expectedRevision: e.head.revision, label: 'c', parentCheckpointId: null, capture: null } as never);
    else await e.submit(edit(e, `e${i}`, `v${i}`));
    if (seen.at(-1) !== e.head.revision) seen.push(e.head.revision);
  }
  const committed = new Set((e as any).current.events.map((event: any) => event.revision));
  for (let lag = 0; lag < seen.length; lag++) {
    const shown = seen[lag], steps = e.presentationUpdates(shown);
    assert.deepEqual(steps.map(u => u.state.revision), seen.slice(lag + 1));
    for (const step of steps) assert.ok(committed.has(step.state.revision) || step.state.revision === seen[0], 'every state it returns is a committed revision');
  }
});
test('the same holds after recovery from a sealed snapshot, where the index was rebuilt from the journal', async () => {
  const host = new MemoryCanvasHost(); host.sealSnapshots = true; const doc = bigDocument(60, 6); host.seed(doc);
  const options = { lease: host.lease, initial: doc, sessionId: 'session-a', snapshotEvery: 7 };
  const live = await CanvasEngine.open(host, 'canvas-a', options);
  const revisions = [live.head.revision];
  for (let i = 0; i < 30; i++) { await live.submit(edit(live, `e${i}`, `v${i}`)); revisions.push(live.head.revision); }
  const fast = await CanvasEngine.open(host, 'canvas-a', options); await fast.verified();
  assert.equal(fast.recoveryStatus!.mode, 'snapshot');
  for (const revision of revisions.slice(0, -1)) assert.deepEqual(fast.presentationUpdates(revision).map(u => u.state.revision), revisions.slice(revisions.indexOf(revision) + 1), 'catching up from before the snapshot rebuilds the documents and returns the committed ones');
  refused(() => fast.presentationUpdates('0'.repeat(64)));
});
