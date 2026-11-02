import test from 'node:test';
import assert from 'node:assert/strict';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { setPropsCommand } from './fixtures/page.ts';
import { bigDocument } from './fixtures/big.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import { loadCheckpoint, captureCheckpoint, jsonBytes, newBlobVerification } from '../src/engine/checkpoints.ts';
import { pageFixture } from './fixtures/page.ts';
import { hashBytes } from '../src/host/storage.ts';
import { hashJson } from '../src/engine/hash.ts';
// Checkpoints name content-addressed blobs and mostly share them. Recovery proves each distinct blob once; these tests hold that to
// what loading every checkpoint on its own proves, and to the aliasing rule: no two checkpoints hold the same mutable node.
async function journal(checkpoints: number, nodes = 200) {
  const host = new MemoryCanvasHost(), doc = bigDocument(nodes); host.seed(doc);
  const options = { lease: host.lease, initial: doc, sessionId: 'session-a', snapshotEvery: 1_000_000 };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  for (let i = 0; i < checkpoints; i++) {
    await engine.submit({ ...setPropsCommand({ branchId: engine.head.branchId, revision: engine.head.revision } as never, 'n0_0', { text: `v${i}` }), eventId: `e${i}`, transactionId: `t${i}` });
    await engine.submit({ kind: 'checkpoint.create', eventId: `cp${i}`, actorId: 'a', checkpointId: `C${i}`, scopeId: 'page', expectedRevision: engine.head.revision, label: `C${i}`, parentCheckpointId: null, capture: null });
  }
  return { host, options, engine };
}
test('recovery reads and proves each distinct checkpoint blob once, and the checkpoints it hydrates equal those loaded one at a time', async () => {
  const { host, options } = await journal(10);
  let reads = 0; const original = host.getBlob.bind(host); host.getBlob = async (id, hash) => { reads++; return original(id, hash); };
  const reopened = await CanvasEngine.open(host, 'canvas-a', options);
  // 10 checkpoints of 201 nodes each would be ~2,000 node blobs read one by one; they share all but the edited leaf and its two ancestors.
  assert.ok(reads < 201 + 10 * 12, `recovery read ${reads} blobs`);
  const hydrated = (reopened as any).checkpointIndex as Map<string, any>, alone = new Map<string, any>();
  for (const record of reopened.checkpoints) alone.set(record.id, await loadCheckpoint(record, hash => original('canvas-a', hash)));
  assert.equal(hydrated.size, 10);
  for (const [id, one] of alone) assert.equal(JSON.stringify(hydrated.get(id)), JSON.stringify(one), `${id} hydrates identically with and without the shared proof`);
});
test('checkpoints that share a blob share one frozen node, so nothing writable is shared and a write cannot reach another checkpoint', async () => {
  const { host, options } = await journal(3, 40);
  const reopened = await CanvasEngine.open(host, 'canvas-a', options), index = (reopened as any).checkpointIndex as Map<string, any>;
  const a = index.get('C0'), b = index.get('C1');
  assert.equal(a.nodes.g3, b.nodes.g3, 'an unchanged node is the same object in both');
  assert.ok(Object.isFrozen(a.nodes.g3) && Object.isFrozen(a.nodes.g3.props) && Object.isFrozen(a.nodes.g3.children));
  const before = JSON.stringify(b.nodes.g3);
  assert.throws(() => { a.nodes.g3.props.tampered = true; }, TypeError); assert.throws(() => { a.nodes.g3.children.push('x'); }, TypeError);
  assert.equal(JSON.stringify(b.nodes.g3), before); assert.equal(JSON.stringify(index.get('C2').nodes.g3), before);
  assert.notEqual(a.nodes.n0_0, b.nodes.n0_0, 'a node that differs between checkpoints is a different object');
  assert.notEqual(a.nodes, b.nodes, 'each checkpoint has its own record of its nodes');
  // What a restore does with them is copy: the working document never holds one.
  const state = (reopened as any).current.state;
  for (const id of Object.keys(state.nodes)) assert.notEqual(state.nodes[id], a.nodes[id]);
});
test('a corrupted blob that checkpoints share is refused at its first read, and recovery publishes nothing', async () => {
  const { host, options, engine } = await journal(4, 40);
  const record = engine.checkpoints[0], shared = Object.values(record.nodes).map(n => n.blobHash).find(h => h);
  assert.ok(shared);
  const bytes = host.blobs.get(shared!)!; const damaged = bytes.slice(); damaged[damaged.length - 3] ^= 0x01;
  assert.notEqual(hashBytes(damaged), shared); host.blobs.set(shared!, damaged);
  const before = JSON.stringify(engine.state);
  await assert.rejects(engine.recover(), /corrupt blob|differs/i);
  assert.equal(JSON.stringify(engine.state), before);
  await assert.rejects(CanvasEngine.open(host, 'canvas-a', options), /corrupt blob|differs/i);
});

// What loading one checkpoint still proves after validating its tree piece by piece and hashing it from shared encodings.
function capture(label = 'C') {
  const captured = captureCheckpoint(pageFixture(), 'page', { id: 'C', label, parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: null, nodeReferences: [] } });
  return { captured, blobs: new Map(captured.blobs.map(b => [b.hash, b.bytes])) };
}
test('loading a checkpoint still refuses a record its manifest does not describe, a wrong tree hash, a forged edge and an invalid text node', async () => {
  const { captured, blobs } = capture(), read = async (h: string) => blobs.get(h)!;
  const loaded = await loadCheckpoint(captured.checkpoint, read);
  assert.equal(loaded.treeHashes!.get('page'), captured.checkpoint.treeHash);
  for (const shared of [undefined, newBlobVerification()]) {
    await assert.rejects(loadCheckpoint({ ...captured.checkpoint, label: 'a different label' }, read, shared), /manifest differs/);
    const resealed = (change: (c: typeof captured.checkpoint) => void) => { const c = structuredClone(captured.checkpoint); change(c); const { manifestBlobHash, ...metadata } = c; const bytes = jsonBytes(metadata); c.manifestBlobHash = hashBytes(bytes); blobs.set(c.manifestBlobHash, bytes); return c; };
    await assert.rejects(loadCheckpoint(resealed(c => { c.treeHash = '0'.repeat(64); }), read, shared), /subtree hash differs/);
    await assert.rejects(loadCheckpoint(resealed(c => { c.nodes.main.blobHash = c.nodes.search.blobHash; }), read, shared), /semantic hash|Merkle|identity/);
    await assert.rejects(loadCheckpoint(resealed(c => { delete (c.nodes as Record<string, unknown>).search; }), read, shared), /ownership|Merkle|missing/);
  }
});
test('a checkpoint\'s text node that holds children is refused by the node schema, as the whole-document validation refused it', async () => {
  const doc = pageFixture(); doc.nodes.main.children = ['search']; doc.nodes.sidebar.children = [];
  const hostile = captureCheckpoint({ ...doc, nodes: { ...doc.nodes, main: { ...doc.nodes.main, type: 'VStack', props: {} } } }, 'page', { id: 'C', label: 'C', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: null, nodeReferences: [] } });
  const blobs = new Map(hostile.blobs.map(b => [b.hash, b.bytes]));
  // Turn the valid VStack into a text node in its stored blob and reseal the chain of hashes above it, so only the schema can object.
  const ref = hostile.checkpoint.nodes.main, body = JSON.parse(new TextDecoder().decode(blobs.get(ref.blobHash)!)); body.node.type = 'text'; body.node.props = { text: 'x' };
  const bytes = jsonBytes(body), blobHash = hashBytes(bytes); blobs.set(blobHash, bytes);
  const semantic = hashJson(body as never);
  const forged = structuredClone(hostile.checkpoint); forged.nodes.main = { hash: semantic, blobHash };
  const rootBody = JSON.parse(new TextDecoder().decode(blobs.get(forged.nodes.page.blobHash)!)); rootBody.children = rootBody.children.map((c: { id: string }) => c.id === 'main' ? { id: 'main', hash: semantic, blobHash } : c);
  const rootBytes = jsonBytes(rootBody), rootBlob = hashBytes(rootBytes); blobs.set(rootBlob, rootBytes); forged.nodes.page = { hash: hashJson(rootBody as never), blobHash: rootBlob };
  const { manifestBlobHash, ...metadata } = forged; const manifest = jsonBytes(metadata); forged.manifestBlobHash = hashBytes(manifest); blobs.set(forged.manifestBlobHash, manifest);
  await assert.rejects(loadCheckpoint(forged, async h => blobs.get(h)!, newBlobVerification()), /text nodes require only text and no children/);
});
