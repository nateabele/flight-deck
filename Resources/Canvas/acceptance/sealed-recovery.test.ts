// A sealed snapshot is a starting state: the production engine against the production native storage (real SQLite, real HMAC seal).
// Native seals a snapshot when an authorized, leased append that carries it commits, and says `sealed` on load only if the seal
// recomputes. This drives that whole path, then damages the seal the ways a file on disk can be damaged.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { join } from 'node:path';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson } from '../src/engine/hash.ts';
import { createDocument } from '../src/engine/model.ts';
import type { DocumentState, EngineCommand } from '../src/engine/protocol.ts';
import { NativeHostProcess, nativeHostAvailable } from '../test/fixtures/native-host.ts';

const skip = nativeHostAvailable ? false : 'native host not built (scripts/build-canvas-native-host.sh)';
const initial = (): DocumentState => createDocument('document-a');
const options = (native: NativeHostProcess) => ({ lease: native.lease, initial: initial(), sessionId: 'session-a' });
const leaves = (state: DocumentState, count: number): EngineCommand => ({ eventId: 'leaves', actorId: 'actor', scopeId: state.rootId, branchId: state.branchId, baseRevision: state.revision, transactionId: 'tx-leaves',
  operations: Array.from({ length: count }, (_, i) => ({ op: 'insert' as const, parentId: state.rootId, beforeId: null, node: { id: `leaf-${i}`, type: 'text', props: { text: `leaf ${i}` }, children: [] } })) });
const edit = (engine: CanvasEngine, n: number): EngineCommand => { const state = engine.state; return { eventId: `edit-${n}`, actorId: 'actor', scopeId: 'leaf-0', branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${n}`, operations: [{ op: 'text', nodeId: 'leaf-0', text: `v${n}` }] }; };
async function history(native: NativeHostProcess, edits: number) {
  const engine = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
  await engine.submit(leaves(engine.state, 40));
  for (let n = 1; n <= edits; n++) await engine.submit(edit(engine, n));
  return engine;
}
const database = (native: NativeHostProcess) => new DatabaseSync(join(native.root, 'journal.sqlite'));

test('native seals the engine\'s snapshot on the leased append that carries it, and a reopened engine starts from it', { skip, timeout: 120_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const live = await history(native, 230);                                  // 231 events; snapshots at 100 and 200
    assert.equal((await native.stats()).snapshot, 200);
    const db = database(native); const row = db.prepare('SELECT seq, length(seal) AS length FROM snapshots ORDER BY seq DESC LIMIT 1').get() as { seq: number; length: number }; db.close();
    assert.deepEqual({ ...row }, { seq: 200, length: 64 }, 'a hex HMAC beside the snapshot row');
    await native.replaceLease();
    const fast = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
    assert.deepEqual(fast.recoveryStatus, { mode: 'snapshot', reason: null, absorbed: 200, reduced: 31 });
    assert.equal(hashJson(fast.state), hashJson(live.state)); assert.equal(fast.lastSeq, 231);
    // Request dedup stays exact for a request from before the snapshot.
    const original = fast.committedEvent('edit-1')!;
    const retry = await fast.submit({ eventId: 'edit-1', actorId: 'actor', scopeId: 'leaf-0', branchId: original.branchId, baseRevision: original.baseRevision, transactionId: 'tx-1', operations: [{ op: 'text', nodeId: 'leaf-0', text: 'v1' }] });
    assert.equal(retry.duplicate, true, 'a retry of a request from before the snapshot is acknowledged as a duplicate, from the rebuilt request index'); assert.equal(fast.lastSeq, 231);
    // The next edits go through the normal path from the sealed start.
    await fast.submit(edit(fast, 999)); assert.equal(fast.lastSeq, 232);
  } finally { native.close(); }
});
for (const [name, damage, reason] of [
  ['cleared (a snapshot written before seals existed)', 'UPDATE snapshots SET seal = NULL', 'the snapshot is not sealed'],
  ['flipped', "UPDATE snapshots SET seal = CASE substr(seal, 1, 1) WHEN '0' THEN '1' || substr(seal, 2) ELSE '0' || substr(seal, 2) END", 'the snapshot is not sealed'],
  ['copied from an earlier snapshot', 'UPDATE snapshots SET seal = (SELECT seal FROM snapshots WHERE seq = 100) WHERE seq = 200', 'the snapshot is not sealed'],
] as const) {
  test(`a ${name} seal is not trusted: native reports it unsealed and the engine replays the whole journal to the same state`, { skip, timeout: 120_000 }, async () => {
    const native = new NativeHostProcess(); await native.open();
    try {
      const live = await history(native, 230);
      const db = database(native); db.exec(damage); db.close();
      await native.replaceLease();
      const slow = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
      assert.deepEqual(slow.recoveryStatus, { mode: 'full', reason, absorbed: 0, reduced: 231 });
      assert.equal(hashJson(slow.state), hashJson(live.state));
    } finally { native.close(); }
  });
}
test('a journal whose events were changed after the seal is not recovered from the snapshot, and a state the journal does not produce is not accepted', { skip, timeout: 120_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    await history(native, 230);
    const db = database(native);
    // An event inside the sealed prefix is rewritten on disk (the seal still verifies: it covers the snapshot, not the events).
    const body = JSON.parse(new TextDecoder().decode((db.prepare('SELECT body FROM events WHERE seq = 50').get() as { body: Uint8Array }).body));
    body.payload.operations[0].text = 'forged edit'; db.prepare('UPDATE events SET body = ? WHERE seq = 50').run(new TextEncoder().encode(JSON.stringify(body))); db.close();
    await native.replaceLease();
    // The digest pass notices it is not the journal that was sealed, so the engine replays the journal itself, and the journal then refuses to be
    // what its own revisions say it is. Nothing is published.
    await assert.rejects(CanvasEngine.open(native.host(), 'canvas-a', options(native)), /derived revision differs|hash/i);
  } finally { native.close(); }
});
test('a canvas opened after a long full replay and never edited is sealed through the native snapshot-only call, with no event appended', { skip, timeout: 120_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const engine = await CanvasEngine.open(native.host(), 'canvas-a', { ...options(native), snapshotEvery: 1_000_000 });
    await engine.submit(leaves(engine.state, 40));
    for (let n = 1; n <= 140; n++) await engine.submit(edit(engine, n));
    assert.equal((await native.stats()).snapshot, null, 'no snapshot exists');
    await native.replaceLease();
    const slow = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
    assert.equal(slow.recoveryStatus!.mode, 'full');
    assert.equal((await native.stats()).snapshot, null, 'nothing is written before native acknowledges readiness');
    await slow.sealAfterReady();
    const stats = await native.stats();
    assert.deepEqual({ lastSeq: stats.lastSeq, snapshot: stats.snapshot }, { lastSeq: 141, snapshot: 141 }, 'a snapshot of the head, and no event appended for it');
    const db = database(native); const row = db.prepare('SELECT length(seal) AS length FROM snapshots WHERE seq = 141').get() as { length: number }; db.close();
    assert.equal(row.length, 64, 'sealed by native, as an append would');
    await native.replaceLease();
    const fast = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
    assert.deepEqual(fast.recoveryStatus, { mode: 'snapshot', reason: null, absorbed: 141, reduced: 0 });
    assert.equal(hashJson(fast.state), hashJson(slow.state));
  } finally { native.close(); }
});
