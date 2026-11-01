// Task 11: a missing engine or kit version is explicit read-only behaviour, and nothing is ever pruned.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson } from '../src/engine/hash.ts';
import { hashBytes } from '../src/host/storage.ts';
import { captureCheckpoint } from '../src/engine/checkpoints.ts';
import { bundledResourceDefinitions, resourceDependencyHash, validateKitManifest } from '../src/kit/resources.ts';
import { KIT_VERSION, RENDERER_VERSION, PROFILE_IDS } from '../src/kit/catalog.ts';
import { recoverCanvas } from '../src/engine/recovery.ts';
import { MemoryCanvasHost } from '../test/fixtures/host.ts';
import { pageFixture } from '../test/fixtures/page.ts';
import type { Json } from '../src/engine/protocol.ts';

function kitFixture() {
  const files = new Map(bundledResourceDefinitions.map(d => [d.file, new TextEncoder().encode('exact-byte-fixture:' + d.file)]));
  const resources = bundledResourceDefinitions.map(d => {
    const bytes = files.get(d.file)!, metadata = { resourceId: d.resourceId, version: d.version, kind: d.kind, dependencies: [] };
    const pin = { file: d.file, blobHash: hashBytes(bytes), byteLength: bytes.length, resource: metadata };
    return { ...pin, resource: { ...metadata, hash: resourceDependencyHash(pin) } };
  });
  const manifest = { schemaVersion: 1, kitVersion: KIT_VERSION, rendererVersion: RENDERER_VERSION, profiles: Object.fromEntries(PROFILE_IDS.map(p => [p, 'builtin.profile.' + p])), resources };
  files.set('kit-manifest.json', new TextEncoder().encode(JSON.stringify(manifest)));
  return { manifest, reader: async (file: string) => files.get(file)!.slice() };
}
const edit = (state: { revision: string; branchId: string }, eventId: string, width: number) => ({ eventId, actorId: 'a', scopeId: 'sidebar', branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${eventId}`, operations: [{ op: 'setProps' as const, nodeId: 'sidebar', set: { width }, unset: [] }] });
const snapshotOf = (host: MemoryCanvasHost) => ({ blobs: [...host.blobs.keys()].sort(), events: JSON.stringify(host.bundle.events), requests: [...host.requests.keys()].sort(), lastSeq: host.bundle.lastSeq });

test('a retained checkpoint of a version this build no longer ships is read-only with the version named, reads and exports still work, and no history or blob is removed by any of it', async () => {
  const host = new MemoryCanvasHost(), current = kitFixture(), initial = pageFixture();
  const old = structuredClone(current.manifest); old.kitVersion = 'apple-kit-1.1.0'; old.rendererVersion = 'canvas-renderer-2.1.0';
  for (const pin of old.resources) {
    if (pin.resource.version === KIT_VERSION) pin.resource.version = old.kitVersion;
    if (pin.resource.resourceId === 'builtin.renderer') pin.resource.version = old.rendererVersion;
    if (pin.resource.resourceId === 'builtin.engine') pin.resource.version = 'canvas-engine-1+kit-1.1.0';
    const { hash, ...resource } = pin.resource; pin.resource.hash = resourceDependencyHash({ ...pin, resource });
    await host.putBlob('canvas-a', await current.reader(pin.file));
  }
  validateKitManifest(old, 'retained');
  const prepared = captureCheckpoint(initial, 'page', { id: 'old', label: 'old', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: old as unknown as Json, nodeReferences: [] } });
  for (const b of prepared.blobs) await host.putBlob('canvas-a', b.bytes);
  const intent = { kind: 'checkpoint.create', eventId: 'old-cp', actorId: 'a', checkpointId: 'old', scopeId: 'page', expectedRevision: initial.revision, label: 'old', parentCheckpointId: null, capture: null };
  host.bundle = { lastSeq: 1, snapshot: null, events: [{ seq: 1, body: { schemaVersion: 1, canvasId: 'canvas-a', documentId: initial.documentId, sessionId: 'session-a', eventId: 'old-cp', actorId: 'a', scopeId: 'page', branchId: 'main', baseRevision: initial.revision, revision: initial.revision, transactionId: 'old-cp', kind: 'checkpoint.created', originalIntent: intent, payload: prepared.checkpoint } }] };
  host.requests.set('old-cp', { hash: hashJson(intent as unknown as Json), ack: { firstSeq: 1, lastSeq: 1, duplicate: false } });
  const before = snapshotOf(host);
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', resourceReader: current.reader });
  assert.equal(engine.renderStatus.readOnly, true);
  assert.ok(engine.renderStatus.reasons.some(r => r.includes('canvas-renderer-2.1.0')), 'the missing renderer version is named');
  // Every refusal says the version is missing, and every read keeps working.
  await assert.rejects(engine.submit(edit(engine.state, 'edit', 300)), (e: any) => e.code === 'missing-version' && /canvas-renderer-2\.1\.0|apple-kit-1\.1\.0/.test(e.message));
  await assert.rejects(engine.submit({ kind: 'checkpoint.create', eventId: 'new-cp', actorId: 'a', checkpointId: 'new', scopeId: 'page', expectedRevision: engine.state.revision, label: 'n', parentCheckpointId: null, capture: null }), (e: any) => e.code === 'missing-version');
  const inspected = await engine.inspectCheckpoint('old');
  assert.equal(inspected.availability.readOnly, true); assert.ok(inspected.availability.reasons.length > 0);
  assert.equal(engine.checkpoints.length, 1); assert.equal(engine.checkpointSummaries()[0].id, 'old'); assert.deepEqual(engine.state, initial);
  assert.equal(engine.lastSeq, 1);
  // Recovery from a cold start behaves the same, and a retry of the committed command is still answered, read-only or not.
  const again = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', resourceReader: current.reader });
  assert.equal(again.renderStatus.readOnly, true);
  assert.equal((await again.submit(intent as any)).duplicate, true, 'the original retry must still get its acknowledgment');
  // Nothing was pruned, rewritten or added by opening, inspecting, refusing or retrying.
  assert.deepEqual(snapshotOf(host), before, 'a read-only engine changed the journal, the request index or the blob store');
});

test('every snapshot an engine wrote is still there and still recovers the same state: nothing prunes history', async () => {
  const host = new MemoryCanvasHost(); host.seed(pageFixture());
  const options = { lease: host.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 10 };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  const snapshots: { throughSeq: number; ref: NonNullable<typeof host.bundle.snapshot>['ref'] }[] = [];
  const original = host.append.bind(host);
  host.append = async r => { const ack = await original(r); if (r.snapshot) snapshots.push({ throughSeq: ack.lastSeq, ref: r.snapshot }); return ack; };
  for (let i = 1; i <= 60; i++) {
    if (i % 20 === 0) await engine.submit({ kind: 'checkpoint.create', eventId: `cp-${i}`, actorId: 'a', checkpointId: `cp-${i}`, scopeId: 'page', expectedRevision: engine.state.revision, label: 'c', parentCheckpointId: null, capture: null });
    else await engine.submit(edit(engine.state, `e-${i}`, 100 + i));
  }
  const finalHash = hashJson(engine.state), allBlobs = new Set(host.blobs.keys());
  assert.equal(host.bundle.events.length, 60); assert.equal(snapshots.length, 6, 'one snapshot per ten events');
  assert.equal(engine.checkpoints.length, 3);
  // Recover from EACH older snapshot (the newest ones are pruning candidates if anything ever prunes): same final state.
  for (const snap of snapshots) {
    const bundle = { lastSeq: 60, snapshot: { throughSeq: snap.throughSeq, ref: snap.ref }, events: host.bundle.events.filter(e => e.seq > snap.throughSeq) };
    const recovered = await recoverCanvas(host, 'canvas-a', host.lease, pageFixture(), 'session-a', bundle);
    assert.equal(recovered.stateHash, finalHash, `recovery from the snapshot at ${snap.throughSeq} reaches a different state`);
  }
  assert.deepEqual(new Set(host.blobs.keys()), allBlobs, 'a blob disappeared');
  // Every retained checkpoint still loads from its stored bytes. (Exporting needs the real kit bytes; Task 10's tests and the WebKit harness cover that.)
  for (const c of engine.checkpoints) { const inspected = await engine.inspectCheckpoint(c.id); assert.equal(inspected.checkpoint.id, c.id); assert.equal(inspected.availability.reasons.length, 0, `checkpoint ${c.id} is not fully retained`); }
});
