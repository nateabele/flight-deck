import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson, hashScope } from '../src/engine/hash.ts';
import { hashBytes } from '../src/host/storage.ts';
import { captureCheckpoint, loadCheckpoint } from '../src/engine/checkpoints.ts';
import { bundledResourceDefinitions, resourceDependencyHash, validateKitManifest } from '../src/kit/resources.ts';
import { KIT_VERSION, RENDERER_VERSION, PROFILE_IDS } from '../src/kit/catalog.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';
import type { AppendRequest, Json } from '../src/engine/protocol.ts';
import { planRestore, applyRestore } from '../src/engine/restore.ts';
import { emptyDependencies } from '../src/engine/dependencies.ts';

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
test('all exact resource and transitive Merkle bytes are indexed natively, with distinct semantic hashes', async () => {
  class Host extends MemoryCanvasHost { appended: AppendRequest[] = []; override async append(r: AppendRequest) { this.appended.push(structuredClone(r)); return super.append(r); } }
  const host = new Host(), kit = kitFixture(), initial = pageFixture();
  const options = { lease: host.lease, initial, sessionId: 'session-a', snapshotEvery: 1, resourceReader: kit.reader };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  const command = { kind: 'checkpoint.create' as const, eventId: 'checkpoint', actorId: 'a', checkpointId: 'C1', scopeId: 'page', expectedRevision: initial.revision, label: 'C1', parentCheckpointId: null, capture: null };
  await engine.submit(command);
  const cp = engine.checkpoints[0], refs = host.appended[0].blobRefs;
  for (const pin of kit.manifest.resources) {
    assert.notEqual(pin.resource.hash, pin.blobHash); assert.ok(refs.includes(pin.blobHash));
    assert.deepEqual(await host.getBlob('canvas-a', pin.blobHash), await kit.reader(pin.file));
    assert.ok(!refs.includes(pin.resource.hash));
  }
  for (const node of Object.values(cp.nodes)) assert.ok(refs.includes(node.blobHash));
  for (const hash of [cp.manifestBlobHash, cp.dependencyBlobHash]) assert.ok(refs.includes(hash));
  assert.deepEqual((await CanvasEngine.open(host, 'canvas-a', options)).checkpoints, engine.checkpoints);
  host.bundle.snapshot = null;
  assert.equal((await (await CanvasEngine.open(host, 'canvas-a', options)).submit(command)).duplicate, true);
});
test('checkpoint structural sharing preserves __proto__ node identity and literal JSON props', async () => {
  const state = pageFixture();
  state.nodes.sidebar.children.push('__proto__');
  Object.defineProperty(state.nodes, '__proto__', { value: { id: '__proto__', type: 'Text', props: JSON.parse('{"text":"literal","__proto__":{"kept":true},"é":1,"é":2}'), children: [] }, enumerable: true });
  const prepared = captureCheckpoint(state, 'page', { id: 'C', label: 'C', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: null, nodeReferences: [] } });
  const blobs = new Map(prepared.blobs.map(b => [b.hash, b.bytes]));
  const loaded = await loadCheckpoint(prepared.checkpoint, async hash => blobs.get(hash)!);
  assert.deepEqual(loaded.nodes.__proto__, state.nodes.__proto__);
  const live = structuredClone(state); live.nodes.sidebar.children = ['search']; delete live.nodes.__proto__; live.tombstones.push('__proto__');
  const plan = planRestore(live, loaded, { eventId: 'restore-proto', actorId: 'a', checkpointId: 'C', scopeId: '__proto__', expectedRevision: live.revision, expectedScopeHash: hashJson(null), statePolicy: 'preserve-compatible', insertion: { parentId: 'sidebar', beforeId: null } }, emptyDependencies());
  assert.deepEqual(plan.conflicts, []); assert.deepEqual(applyRestore(live, loaded, plan).nodes.__proto__, state.nodes.__proto__);
});
test('generic resource content addresses join transitive blobRefs; changed shared token/provider/action block', async () => {
  const host = new MemoryCanvasHost(), initial = pageFixture(), bytes = new TextEncoder().encode('provider exact bytes');
  const blobHash = await host.putBlob('canvas-a', bytes);
  const providerBody = { resourceId: 'provider', version: '1', kind: 'provider' as const, dependencies: [], blobHash, byteLength: bytes.length };
  const provider = { ...providerBody, hash: hashJson(providerBody) };
  const token = { resourceId: 'tokens', version: '1', kind: 'tokens' as const, dependencies: [{ resourceId: provider.resourceId, version: provider.version, hash: provider.hash }], hash: hashJson('tokens-1') };
  initial.nodes.page.props.resourceRefs = [{ resourceId: token.resourceId, version: token.version, hash: token.hash }];
  initial.nodes.page.props.action = 'save';
  const appends: AppendRequest[] = [], append = host.append.bind(host);
  host.append = async request => { appends.push(structuredClone(request)); return append(request); };
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
  let id = 0; const metadata = async (kind: 'resource' | 'action', payload: any) => engine.submitMetadata({ eventId: 'm' + (++id), actorId: 'a', scopeId: 'page', transactionId: 'tx', kind, payload });
  await metadata('resource', provider); await metadata('resource', token); await metadata('action', { actionId: 'save', version: '1', kind: 'submit', resource: null });
  await engine.submit({ kind: 'checkpoint.create', eventId: 'checkpoint', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: initial.revision, label: 'C1', parentCheckpointId: null, capture: null });
  const body = host.bundle.events.at(-1)!.body as any;
  const dep = JSON.parse(new TextDecoder().decode(await host.getBlob('canvas-a', body.payload.dependencyBlobHash)));
  assert.equal(dep.resources.find((r: any) => r.resourceId === 'provider').blobHash, blobHash);
  assert.ok(appends.at(-1)!.blobRefs.includes(blobHash));
  for (const [kind, payload] of [['resource', { ...provider, version: '2', hash: hashJson({ ...providerBody, version: '2' }) }], ['resource', { ...token, version: '2', hash: hashJson('tokens-2') }], ['action', { actionId: 'save', version: '2', kind: 'submit', resource: null }]] as const) await metadata(kind, payload);
  const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'sidebar'), statePolicy: 'preserve-compatible' as const, insertion: null };
  const plan = await engine.previewRestore(request);
  for (const name of ['provider', 'tokens', 'save']) assert.ok(plan.conflicts.some(c => c.explanation.includes(name)));
  const before = { state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size };
  await assert.rejects(engine.submit({ kind: 'restore.apply', request, planHash: plan.planHash }));
  assert.deepEqual({ state: engine.state, seq: host.bundle.lastSeq, blobs: host.blobs.size }, before);
  assert.equal(host.receipts.size, 0);
});
test('retained old executable/profile bytes recover read-only with explicit version reasons, never current-kit substitution', async () => {
  const host = new MemoryCanvasHost(), current = kitFixture(), initial = pageFixture();
  const old = structuredClone(current.manifest); old.kitVersion = 'apple-kit-1.1.0'; old.rendererVersion = 'canvas-renderer-2.1.0';
  for (const pin of old.resources) {
    if (pin.resource.version === KIT_VERSION) pin.resource.version = old.kitVersion;
    if (pin.resource.resourceId === 'builtin.renderer') pin.resource.version = old.rendererVersion;
    if (pin.resource.resourceId === 'builtin.engine') pin.resource.version = 'canvas-engine-1+kit-1.1.0';
    const { hash, ...resource } = pin.resource; pin.resource.hash = resourceDependencyHash({ ...pin, resource });
    await host.putBlob('canvas-a', await current.reader(pin.file));
  }
  validateKitManifest(old, 'retained'); assert.throws(() => validateKitManifest(old));
  const prepared = captureCheckpoint(initial, 'page', { id: 'old', label: 'old', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: old as unknown as Json, nodeReferences: [] } });
  for (const b of prepared.blobs) await host.putBlob('canvas-a', b.bytes);
  const intent = { kind: 'checkpoint.create', eventId: 'old-cp', actorId: 'a', checkpointId: 'old', scopeId: 'page', expectedRevision: initial.revision, label: 'old', parentCheckpointId: null, capture: null };
  host.bundle = { lastSeq: 1, snapshot: null, events: [{ seq: 1, body: { schemaVersion: 1, canvasId: 'canvas-a', documentId: initial.documentId, sessionId: 'session-a', eventId: 'old-cp', actorId: 'a', scopeId: 'page', branchId: 'main', baseRevision: initial.revision, revision: initial.revision, transactionId: 'old-cp', kind: 'checkpoint.created', originalIntent: intent, payload: prepared.checkpoint } as unknown as Json }] };
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', resourceReader: current.reader });
  assert.equal(engine.renderStatus.readOnly, true);
  assert.ok(engine.renderStatus.reasons.some(r => r.includes('canvas-renderer-2.1.0')));
  const before = host.blobs.size;
  await assert.rejects(engine.submit({ eventId: 'edit', actorId: 'a', scopeId: 'sidebar', transactionId: 'tx', branchId: 'main', baseRevision: initial.revision, operations: [{ op: 'setProps', nodeId: 'sidebar', set: { width: 200 }, unset: [] }] }), /version/);
  assert.equal(host.bundle.lastSeq, 1); assert.equal(host.blobs.size, before);
});
