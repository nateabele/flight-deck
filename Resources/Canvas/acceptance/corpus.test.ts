import { test } from 'node:test';
import assert from 'node:assert/strict';
import { writeCorpus, engineCorpus, bundles, corpusDocument } from './corpus.ts';
import { recoverCanvas } from '../src/engine/recovery.ts';
import { hashJson } from '../src/engine/hash.ts';

const small = { nodes: 100, events: 60, checkpoints: 3 };
test('the corpus writer produces byte for byte what the engine commits (journal, snapshot, blobs)', async () => {
  const written = await writeCorpus(small, 20), built = await engineCorpus(small, 20);
  assert.equal(written.host.bundle.lastSeq, 60);
  assert.deepEqual(written.host.bundle.events, built.host.bundle.events);
  assert.deepEqual(written.host.bundle.snapshot, built.host.bundle.snapshot);
  assert.deepEqual([...written.host.blobs.keys()].sort(), [...built.host.blobs.keys()].sort());
  assert.equal(hashJson(written.state), hashJson(built.engine.state));
  assert.equal(built.engine.checkpoints.length, 3);
});
const shape = { nodes: 100, events: 200, checkpoints: 4 };
test('recovery from the whole journal and recovery paged from storage under a mid-journal snapshot reach the same committed hashes and request index', async () => {
  const w = await writeCorpus(shape, 100, seq => seq === 150), { full, snapshotTail } = bundles(w);
  assert.equal(snapshotTail.events.length, 0, 'the header carries no events: the journal is paged');
  const a = await recoverCanvas(w.host, 'canvas-a', w.host.lease, corpusDocument(shape.nodes), 'session-a', structuredClone(full));
  w.host.pageRequests.length = 0;
  const b = await recoverCanvas(w.host, 'canvas-a', w.host.lease, corpusDocument(shape.nodes), 'session-a', structuredClone(snapshotTail));
  assert.equal(a.throughSeq, 200); assert.equal(b.throughSeq, 200);
  assert.equal(a.stateHash, b.stateHash); assert.equal(a.stateHash, hashJson(w.state));
  assert.deepEqual(a.requests, b.requests); assert.deepEqual(a.events, b.events);
  assert.equal(a.requests.length, 200);
  assert.deepEqual(w.host.pageRequests, [0, 128], 'two bounded pages cover 200 events');
});
test('a tampered journal event is refused by both recovery paths, and a snapshot that names a different journal prefix is refused', async () => {
  const w = await writeCorpus(shape, 100, seq => seq === 150), { full, snapshotTail } = bundles(w);
  const forged = structuredClone(full); (forged.events[175].body as any).revision = '0'.repeat(64);
  await assert.rejects(recoverCanvas(w.host, 'canvas-a', w.host.lease, corpusDocument(shape.nodes), 'session-a', forged));
  const stored = w.host.bundle.events[10]; const original = JSON.stringify(stored.body);
  (stored.body as any).actorId = 'forged';
  await assert.rejects(recoverCanvas(w.host, 'canvas-a', w.host.lease, corpusDocument(shape.nodes), 'session-a', structuredClone(snapshotTail)));
  stored.body = JSON.parse(original);
  // The snapshot's digest binds it to the exact journal prefix it summarized.
  const snap = JSON.parse(new TextDecoder().decode(w.host.blobs.get(w.host.bundle.snapshot!.ref.hash)!));
  snap.journalDigest = '1'.repeat(64);
  const { hashBytes } = await import('../src/host/storage.ts');
  const bytes = new TextEncoder().encode(JSON.stringify(snap)), hash = hashBytes(bytes); w.host.blobs.set(hash, bytes);
  await assert.rejects(recoverCanvas(w.host, 'canvas-a', w.host.lease, corpusDocument(shape.nodes), 'session-a', { ...structuredClone(snapshotTail), snapshot: { throughSeq: 150, ref: { ...w.host.bundle.snapshot!.ref, hash } } }), /hash|differs/i);
});
