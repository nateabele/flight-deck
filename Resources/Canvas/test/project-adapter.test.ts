import test from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson, hashScope } from '../src/engine/hash.ts';
import { hashBytes } from '../src/host/storage.ts';
import { discoverProject } from '../src/project/discover.ts';
import { AdapterChannel, adapterResource, capabilitiesFor, mountInShell, selectAdapter } from '../src/project/adapter.ts';
import { parseAdapterManifest } from '../src/project/adapter-manifest.ts';
import { IsolatedWebAdapter } from '../src/project/isolated.ts';
import { captureIdentity } from '../src/engine/checkpoints.ts';
import { FakeNativeAdapter } from './fixtures/native-adapter.ts';
import { projectResources, registerProjectResources } from '../src/project/register.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';
import { memoryProject, webProject, swiftProject } from './fixtures/project.ts';

const web = async () => (await discoverProject(memoryProject(webProject).reader)).manifest;
const native = async () => (await discoverProject(memoryProject(swiftProject).reader)).manifest;
const refusal = (code: string) => (error: unknown) => (error as { code?: string }).code === code;

test('capability declarations are explicit, and approximations carry a label', () => {
  const builtin = capabilitiesFor('builtin-kit'), tokens = capabilitiesFor('project-tokens'), recipes = capabilitiesFor('native-recipes'), isolated = capabilitiesFor('isolated-web');
  assert.deepEqual([builtin.runsProjectCode, builtin.isolation, builtin.approximation, builtin.approximationLabel], [false, 'none', false, null]);
  assert.equal(tokens.approximation, true); assert.match(tokens.approximationLabel!, /approximation/i); assert.equal(tokens.runsProjectCode, false);
  assert.equal(recipes.approximation, true); assert.match(recipes.approximationLabel!, /not native execution/i); assert.equal(recipes.perControlHistory, true);
  assert.deepEqual([isolated.runsProjectCode, isolated.isolation, isolated.interactive], [true, 'separate-webview', true]);
  for (const caps of [builtin, tokens, recipes, isolated]) assert.ok(Object.isFrozen(caps));
  assert.ok([tokens, recipes].every(c => c.approximation === (c.approximationLabel !== null)));
});
test('the built-in kit needs no project tooling; project adapters require an explicit matching selection', async () => {
  assert.equal(selectAdapter({ adapter: 'builtin-kit' }, null, new Set()).capabilities.id, 'builtin-kit');
  const manifest = await web();
  assert.throws(() => selectAdapter({ adapter: 'project-tokens' }, null, new Set()), refusal('manifest_required'));
  assert.throws(() => selectAdapter({ adapter: 'project-tokens', manifestHash: 'f'.repeat(64) }, manifest, new Set()), refusal('manifest_changed'));
  const chosen = selectAdapter({ adapter: 'project-tokens', manifestHash: manifest.hash }, manifest, new Set());
  assert.equal(chosen.label, capabilitiesFor('project-tokens').approximationLabel);
  assert.throws(() => selectAdapter({ adapter: 'native-recipes', manifestHash: manifest.hash }, manifest, new Set()), refusal('adapter_unavailable'), 'a web project has no native recipes');
  const swift = await native();
  assert.equal(selectAdapter({ adapter: 'native-recipes', manifestHash: swift.hash }, swift, new Set()).capabilities.approximation, true);
  for (const bad of [null, { adapter: 'other' }, { adapter: 'builtin-kit', extra: 1 }, 'builtin-kit']) assert.throws(() => selectAdapter(bad, null, new Set()), refusal('adapter_request'));
});
test('running real project code needs an explicit confirmation, an installed isolated adapter and a matching manifest', async () => {
  const manifest = await web();
  const request = { adapter: 'isolated-web', manifestHash: manifest.hash };
  assert.throws(() => selectAdapter(request, manifest, new Set(['isolated-web'])), refusal('confirmation_required'));
  assert.throws(() => selectAdapter({ ...request, confirm: true }, manifest, new Set()), refusal('adapter_unavailable'), 'no isolated adapter is installed in this build');
  const chosen = selectAdapter({ ...request, confirm: true }, manifest, new Set(['isolated-web']));
  assert.equal(chosen.capabilities.isolation, 'separate-webview');
});
test('project code never mounts in the privileged shell document', () => {
  assert.throws(() => mountInShell({ capabilities: capabilitiesFor('isolated-web') }), refusal('isolation_required'));
  assert.doesNotThrow(() => mountInShell({ capabilities: capabilitiesFor('builtin-kit') }));
});
test('the adapter channel drops anything not from the registered source, origin, instance and nonce, or not a bounded known reply', () => {
  const frame = {}, sent: unknown[] = [];
  const channel = new AdapterChannel({ source: frame, origin: 'fdproject://app', nonce: 'n-1', instance: 'i-1', maxBytes: 4096, post: m => sent.push(m) });
  const ok = (data: unknown, over: Partial<{ source: unknown; origin: string }> = {}) => channel.accept({ source: frame, origin: 'fdproject://app', data, ...over } as never);
  const base = { channel: 'canvas-project-1', nonce: 'n-1', instance: 'i-1', id: 1 };
  assert.deepEqual(ok({ ...base, kind: 'ready' }), { ok: true, message: { kind: 'ready' }, id: 1 });
  assert.deepEqual(ok({ ...base, id: 7, kind: 'applied', revision: 'r1' }), { ok: true, message: { kind: 'applied', revision: 'r1' }, id: 7 });
  assert.equal(ok({ ...base, kind: 'resolved', nodeId: 'save', bounds: { x: 1, y: 2, width: 3, height: 4 } }).ok, true);
  assert.equal(ok({ ...base, kind: 'resolved', nodeId: 'save', bounds: null }).ok, true);
  assert.equal(ok({ ...base, kind: 'ready' }, { source: {} }).ok, false);
  assert.deepEqual(ok({ ...base, kind: 'ready' }, { origin: 'https://evil.example' }), { ok: false, reason: 'origin' });
  assert.deepEqual(ok({ ...base, nonce: 'other', kind: 'ready' }), { ok: false, reason: 'nonce' });
  assert.deepEqual(ok({ ...base, instance: 'i-0', kind: 'ready' }), { ok: false, reason: 'instance' }, 'a reply from a replaced instance is discarded');
  assert.deepEqual(ok({ ...base, id: 0, kind: 'ready' }), { ok: false, reason: 'schema' });
  assert.deepEqual(ok({ ...base, id: undefined, kind: 'ready' }), { ok: false, reason: 'schema' });
  assert.deepEqual(ok({ ...base, channel: 'x', kind: 'ready' }), { ok: false, reason: 'schema' });
  // Project code cannot name a native effect, comment, send, or any kind outside the allowlist.
  for (const kind of ['native.send', 'feedback.send', 'bridge', 'apply', 'deliveryIntent', '__proto__', 'selection']) assert.deepEqual(ok({ ...base, kind, text: 'x' }), { ok: false, reason: 'schema' }, kind);
  assert.equal(ok({ ...base, kind: 'error', message: 'x'.repeat(5000) }).ok, false);
  assert.equal(ok({ ...base, kind: 'resolved', nodeId: 'a', bounds: { x: 1e9, y: 0, width: 1, height: 1 } }).ok, false, 'geometry is bounded');
  assert.equal(ok({ ...base, kind: 'resolved', nodeId: 'a', bounds: { x: 0, y: 0, width: -1, height: 1 } }).ok, false);
  assert.deepEqual(ok({ ...base, kind: 'applied', revision: 'r1', extra: 1 }), { ok: false, reason: 'schema' });
  const polluted = JSON.parse('{"channel":"canvas-project-1","nonce":"n-1","instance":"i-1","id":1,"kind":"applied","revision":"r","__proto__":{"x":1}}');
  assert.equal(ok(polluted).ok, false);
  assert.deepEqual(ok('not an object'), { ok: false, reason: 'schema' });
  assert.deepEqual(ok({ ...base, kind: 'error', message: 'y'.repeat(3000) + '"'.repeat(2000) }), { ok: false, reason: 'size' });
});
test('host messages are data-only, bound to the instance and nonce, numbered and bounded', () => {
  const sent: unknown[] = [];
  const channel = new AdapterChannel({ source: {}, origin: 'fdproject://app', nonce: 'n-1', instance: 'i-1', maxBytes: 2048, post: m => sent.push(m) });
  assert.equal(channel.send({ kind: 'dispose', payload: {} }), 1); assert.equal(channel.send({ kind: 'pick', payload: { x: 1, y: 2 } }), 2);
  assert.deepEqual(sent[0], { channel: 'canvas-project-1', nonce: 'n-1', instance: 'i-1', id: 1, kind: 'dispose', payload: {} });
  assert.throws(() => channel.send({ kind: 'apply', payload: { state: { f() {} } } }), refusal('adapter_message'));
  assert.throws(() => channel.send({ kind: 'apply', payload: { state: 'x'.repeat(3000) } }), refusal('adapter_message'));
  assert.throws(() => channel.send({ kind: 'native.send' } as never), refusal('adapter_message'));
  assert.throws(() => channel.send({ kind: 'pick', payload: { x: Infinity, y: 0 } }), refusal('adapter_message'));
  assert.equal(sent.length, 2);
});

// The isolated adapter, driven through a stand-in for native code.
const manifestOf = (stateCapture: boolean) => parseAdapterManifest(new TextEncoder().encode(JSON.stringify({ schemaVersion: 1, name: 'Orders', capabilities: { stateCapture, perControlHistory: false } })));
async function isolated(stateCapture = true) {
  const native = new FakeNativeAdapter(), committed = pageFixture();
  const adapter = new IsolatedWebAdapter(native, manifestOf(stateCapture), 'bundle', { hash: '0'.repeat(64), files: [] }, () => committed);
  return { native, adapter, committed };
}
test('the isolated adapter implements the full adapter interface through validated, numbered envelopes', async () => {
  const { native, adapter } = await isolated();
  assert.deepEqual([adapter.capabilities.runsProjectCode, adapter.capabilities.isolation, adapter.capabilities.stateCapture, adapter.capabilities.perControlHistory], [true, 'separate-webview', true, false]);
  await adapter.mount();
  assert.equal(native.buildDir, 'bundle');
  const state = pageFixture();
  assert.deepEqual(await adapter.apply(state), { deferred: false, resets: [], revision: state.revision });
  assert.equal(adapter.appliedRevision, state.revision); assert.equal(native.page!.revision, state.revision);
  assert.deepEqual(await adapter.resolveElement('search'), { nodeId: 'search', bounds: { x: 10, y: 20, width: 100, height: 30 } });
  assert.equal(await adapter.resolveElement('absent'), null);
  const snapshot = await adapter.captureState(state.revision, 'page');
  assert.deepEqual(snapshot, { schemaVersion: 1, revision: state.revision, controls: [] });
  await assert.rejects(adapter.captureState('other-revision', 'page'), /revision/);
  await adapter.restoreState(snapshot, 'page');
  assert.deepEqual(await adapter.pickAt(5, 5), { nodeId: 'title', bounds: { x: 1, y: 2, width: 3, height: 4 } });
  await adapter.setPickMode(true); assert.equal(native.pickMode, true);
  assert.equal(await adapter.takePick(), null);
  native.picks = { nodeId: 'save', bounds: { x: 1, y: 1, width: 2, height: 2 } };
  assert.equal((await adapter.takePick())?.nodeId, 'save');
  await adapter.highlight('save');
  await adapter.dispose();
  assert.equal(native.disposed, true);
  await assert.rejects(adapter.apply(state), refusal('adapter_disposed'));
});
test('an adapter that declares no state capture refuses capture and restore instead of inventing state', async () => {
  const { adapter } = await isolated(false);
  await adapter.mount(); const state = pageFixture(); await adapter.apply(state);
  await assert.rejects(adapter.captureState(state.revision, 'page'), refusal('adapter_unsupported'));
  await assert.rejects(adapter.restoreState({ schemaVersion: 1, revision: state.revision, controls: [] }, 'page'), refusal('adapter_unsupported'));
});
test('replies that are forged, from another instance, answering another request or of the wrong kind are refused and change nothing', async () => {
  const { native, adapter } = await isolated();
  await adapter.mount(); const state = pageFixture(); await adapter.apply(state);
  const rendered = adapter.appliedRevision;
  const next = { ...state, revision: 'next-revision' };
  for (const [name, tamper] of [
    ['nonce', (r: Record<string, unknown>) => ({ ...r, nonce: 'guess' })], ['instance', (r: Record<string, unknown>) => ({ ...r, instance: 'instance-0' })],
    ['request id', (r: Record<string, unknown>) => ({ ...r, id: 99 })], ['kind', (r: Record<string, unknown>) => ({ ...r, kind: 'restored' })],
    ['native effect', () => ({ channel: 'canvas-project-1', kind: 'native.send' })], ['not JSON', () => 'not json'], ['extra field', (r: Record<string, unknown>) => ({ ...r, token: 'x' })],
    ['other revision', (r: Record<string, unknown>) => ({ ...r, revision: 'something-else' })],
  ] as [string, (r: Record<string, unknown>) => Record<string, unknown> | string][]) {
    native.tamper = tamper;
    await assert.rejects(adapter.apply(next), (e: { code?: string }) => e.code === 'adapter_reply', name);
    assert.equal(adapter.appliedRevision, rendered, `${name}: the shell did not record a revision the adapter did not confirm`);
  }
  native.tamper = r => ({ channel: r.channel, nonce: r.nonce, instance: r.instance, id: r.id, kind: 'error', message: 'boom' });
  await assert.rejects(adapter.apply(next), refusal('adapter_error'));
});
test('after the adapter web process is replaced, the new instance is mounted at the committed revision and the old instance is ignored', async () => {
  const { native, adapter, committed } = await isolated();
  await adapter.mount(); await adapter.apply(committed);
  const oldInstance = native.instanceId;
  native.crash();                                         // the web process ended; native mounted a new, empty instance
  assert.equal(native.page, null);
  committed.revision = 'committed-while-down';            // the engine committed meanwhile; the shell never stopped
  const result = await adapter.resolveElement('search');
  assert.equal(adapter.recoveries, 1);
  assert.equal(native.page!.revision, 'committed-while-down', 'the committed revision, not the last one the old instance showed');
  assert.ok(result);
  assert.notEqual(native.instanceId, oldInstance);
  // A late reply stamped with the old instance is dropped, and nothing else happens.
  native.tamper = r => ({ ...r, instance: oldInstance });
  await assert.rejects(adapter.apply(committed), (e: { code?: string }) => e.code === 'adapter_reply');
  assert.equal(adapter.recoveries, 1);
  // A request still naming the old instance is refused by native code and never reaches the new page.
  const before = native.page!.revision;
  await assert.rejects(native.call(JSON.stringify({ channel: 'canvas-project-1', nonce: 'x', instance: oldInstance, id: 1, kind: 'apply', payload: { state: { ...committed, revision: 'old-instance-write' } } })), refusal('adapter_stale_instance'));
  assert.equal(native.page!.revision, before);
});
test('B: a replacement that applies the wrong revision is not recovered, is retried by the next reconnect, and publishes nothing until it is right', async () => {
  const { native, adapter, committed } = await isolated();
  const events: string[] = [];
  adapter.onRecovery = state => { events.push(state); };
  await adapter.mount(); await adapter.apply(committed);
  const shown = adapter.appliedRevision;
  native.crash();
  committed.revision = 'committed-while-down';
  let wrong = true;
  const real = native.call.bind(native);
  native.call = async envelope => {
    const out = await real(envelope);
    const reply = JSON.parse(out) as Record<string, unknown>;
    return wrong && reply.kind === 'applied' ? JSON.stringify({ ...reply, revision: 'some-other-revision' }) : out;
  };
  await assert.rejects(adapter.reconnect(), (e: { code?: string }) => e.code === 'adapter_reply', 'a mismatching acknowledgment is refused');
  assert.deepEqual(events, ['recovering', 'failed'], 'no recovery success is reported');
  assert.equal(adapter.appliedRevision, shown, 'the revision the shell treats as rendered does not advance');
  // The instance is incomplete, not ready: another reconnect must not take the same-instance early return.
  await assert.rejects(adapter.reconnect(), (e: { code?: string }) => e.code === 'adapter_reply', 'an incomplete instance is retried, not believed');
  assert.deepEqual(events, ['recovering', 'failed', 'recovering', 'failed']);
  wrong = false;
  await adapter.reconnect();
  assert.deepEqual(events, ['recovering', 'failed', 'recovering', 'failed', 'recovering', 'recovered']);
  assert.equal(adapter.appliedRevision, 'committed-while-down');
  assert.equal(native.page!.revision, 'committed-while-down');
  await adapter.reconnect();
  assert.equal(events.length, 6, 'a recovered instance is left alone');
});
test('a crash between the instance check and the call is recovered once, without involving the engine', async () => {
  const { native, adapter, committed } = await isolated();
  await adapter.mount(); await adapter.apply(committed);
  native.crashDuringNextCall = true;
  const resolved = await adapter.resolveElement('search');
  assert.ok(resolved); assert.equal(adapter.recoveries, 1); assert.equal(native.page!.revision, committed.revision);
});
test('project resources register immutably and a checkpoint pins the exact versions it was made with', async () => {
  const manifest = await web();
  const read = async (path: string) => new TextEncoder().encode(webProject[path] as string);
  const bundle = await projectResources(manifest, { tokens: ['src/theme.css'], components: ['Button'] }, read);
  assert.deepEqual(bundle.resources.map(r => [r.resourceId, r.kind]), [['project.component:Button', 'component'], ['project.tokens:src/theme.css', 'tokens']]);
  const tokens = bundle.resources.find(r => r.kind === 'tokens')!;
  assert.equal(tokens.blobHash, hashBytes(await read('src/theme.css')));
  assert.equal(tokens.version, `sha256:${tokens.blobHash!.slice(0, 16)}`);
  const host = new MemoryCanvasHost(), initial = pageFixture();
  initial.nodes.page.props.resourceRefs = [{ resourceId: tokens.resourceId, version: tokens.version, hash: tokens.hash }];
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
  const options = { eventPrefix: 'proj', scopeId: 'page', actorId: 'producer' };
  await registerProjectResources(engine, host, 'canvas-a', bundle, options);
  await registerProjectResources(engine, host, 'canvas-a', bundle, options);   // a retry reuses the event IDs
  assert.equal(host.bundle.lastSeq, 2);
  const adapter = adapterResource({ adapter: 'project-tokens', manifestHash: manifest.hash }, manifest);
  assert.equal(adapter.kind, 'provider'); assert.equal(adapter.version, `project-tokens@${manifest.hash.slice(0, 16)}`);
  await engine.submitMetadata({ eventId: 'adapter-1', actorId: 'producer', scopeId: 'page', transactionId: 'adapter-1', kind: 'resource', payload: adapter });
  await engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: engine.state.revision, label: 'C1', parentCheckpointId: null, capture: null });
  // The same version with different bytes is refused: versions are immutable.
  const other = new TextEncoder().encode('different bytes'), forgedBody = { resourceId: tokens.resourceId, version: tokens.version, kind: 'tokens' as const, dependencies: [], blobHash: await host.putBlob('canvas-a', other), byteLength: other.length };
  await assert.rejects(engine.submitMetadata({ eventId: 'forge', actorId: 'producer', scopeId: 'page', transactionId: 'forge', kind: 'resource', payload: { ...forgedBody, hash: hashJson(forgedBody) } }), /immutable/);
  // A changed token file is a new version of the same resource, registered next to the old one.
  const changedFiles = { ...webProject, 'src/theme.css': ':root{--color-primary:#ff0000}' };
  const changedProject = memoryProject(changedFiles), rediscovered = (await discoverProject(changedProject.reader)).manifest;
  await assert.rejects(projectResources(manifest, { tokens: ['src/theme.css'] }, changedProject.reader.read), { code: 'manifest_changed' }, 'bytes that differ from the manifest are refused');
  const edited = await projectResources(rediscovered, { tokens: ['src/theme.css'] }, changedProject.reader.read);
  const next = edited.resources[0];
  assert.equal(next.resourceId, tokens.resourceId); assert.notEqual(next.version, tokens.version);
  await registerProjectResources(engine, host, 'canvas-a', edited, { ...options, eventPrefix: 'proj2' });
  const pinned = (await engine.inspectCheckpoint('C1')).dependencies.resources.map(r => `${r.resourceId}@${r.version}`);
  assert.ok(pinned.includes(`${tokens.resourceId}@${tokens.version}`) && !pinned.includes(`${next.resourceId}@${next.version}`), pinned.join());
  const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'sidebar'), statePolicy: 'preserve-compatible' as const, insertion: null };
  // The shared token file now has a newer version than the one the checkpoint pinned: a restore
  // is blocked with a concrete dependency conflict, never silently re-pointed at the new bytes.
  const plan = await engine.previewRestore(request);
  assert.ok(plan.conflicts.some(c => c.code === 'dependency' && c.explanation.includes(tokens.resourceId)), JSON.stringify(plan.conflicts));
});
test('a checkpoint of a document with a project component needs that component registered, and pins its exact version', async () => {
  const { readFile } = await import('node:fs/promises');
  const host = new MemoryCanvasHost(), initial = pageFixture();
  initial.nodes.main = { id: 'main', type: 'OrdersTable', props: {}, children: [] };
  const read = async (file: string) => new Uint8Array(await readFile(new URL(`../production/${file}`, import.meta.url)));
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', resourceReader: read });
  const create = (id: string) => ({ kind: 'checkpoint.create' as const, eventId: id, actorId: 'a', checkpointId: id, scopeId: 'page', expectedRevision: engine.state.revision, label: id, parentCheckpointId: null, capture: null });
  await assert.rejects(engine.submit(create('C0')), /OrdersTable is not in the built-in kit; register it/);
  const bytes = new TextEncoder().encode('export const OrdersTable = 1'), blobHash = await host.putBlob('canvas-a', bytes);
  const body = { resourceId: 'project.component:OrdersTable', version: `sha256:${blobHash.slice(0, 16)}`, kind: 'component' as const, dependencies: [], blobHash, byteLength: bytes.length };
  await engine.submitMetadata({ eventId: 'reg', actorId: 'a', scopeId: 'page', transactionId: 'reg', kind: 'resource', payload: { ...body, hash: hashJson(body) } });
  await engine.submit(create('C1'));
  assert.ok((await engine.inspectCheckpoint('C1')).dependencies.resources.some(r => r.resourceId === 'project.component:OrdersTable' && r.version === body.version));
});
test('capture keeps the engine\'s privacy rules: only opted-in, supported controls in scope, under the engine\'s own identity', async () => {
  const { native, adapter } = await isolated();
  const state = pageFixture(); state.nodes.search.props = { captureValue: true }; state.nodes.main.props = { text: 'Main' };
  await adapter.mount(); await adapter.apply(state);
  native.controls = [{ nodeId: 'search', value: 'typed' }, { nodeId: 'ghost', value: 'x' }, { nodeId: 'main', value: 'text nodes hold no state' }, { nodeId: 'search', value: 'duplicate' }];
  const snapshot = await adapter.captureState(state.revision, 'page');
  assert.deepEqual(snapshot.controls, [{ nodeId: 'search', identity: captureIdentity(state.nodes.search), serializerVersion: 1, value: 'typed' }]);
  assert.deepEqual((await adapter.captureState(state.revision, 'sidebar')).controls.map(c => c.nodeId), ['search'], 'inside the scope');
  assert.deepEqual((await adapter.captureState(state.revision, 'main')).controls, [], 'outside the scope');
  native.tamper = r => ({ ...r, revision: 'other' });
  await assert.rejects(adapter.captureState(state.revision, 'page'), (e: { code?: string }) => e.code === 'adapter_reply');
});

// Fix round 2.
const raceWithin = <T>(work: Promise<T>, ms: number) => Promise.race([work, new Promise<'timed out'>(resolve => setTimeout(() => resolve('timed out'), ms))]);
test('F4: disposing an adapter whose page never answers is bounded and still tears the view down', async () => {
  const { native, adapter } = await isolated();
  await adapter.mount(); await adapter.apply(pageFixture());
  native.hang.add('dispose');
  const outcome = await raceWithin(adapter.dispose(), 4000);
  assert.notEqual(outcome, 'timed out', 'dispose waited for project cleanup that never finishes');
  assert.equal(native.disposeCalls, 1, 'native teardown did not depend on the project');
  assert.equal(native.disposed, true);
});
const presentation = (interaction: unknown, scopeId = 'page', statePolicy = 'restore-captured') => ({ scopeId, statePolicy, interaction });
test('F5: a restore-captured render hands the captured values to the adapter and reports only what it restored', async () => {
  const { native, adapter } = await isolated();
  native.restoreReportsIds = true;
  const state = pageFixture(); state.nodes.search.props = { captureValue: true };
  await adapter.mount();
  const captured = { schemaVersion: 1 as const, revision: 'older', controls: [{ nodeId: 'search', identity: captureIdentity(state.nodes.search), serializerVersion: 1 as const, value: 'captured A' }] };
  const result = await adapter.apply(state, presentation(captured));
  assert.equal(native.restores.length, 1, 'restoreState was never called for a restore-captured transition');
  assert.deepEqual(native.restores[0].controls.map(c => c.nodeId), ['search']);
  assert.deepEqual(result.resets, []);
  // The preserve-compatible policy keeps current values: nothing is restored.
  const again = await adapter.apply({ ...state, revision: 'r2' }, presentation(captured, 'page', 'preserve-compatible'));
  assert.equal(native.restores.length, 1); assert.deepEqual(again.resets, []);
});
test('F5: incompatible, deleted and out-of-scope captured controls are reported as resets, and an adapter that restored less is not believed', async () => {
  const { native, adapter } = await isolated();
  native.restoreReportsIds = true;
  const state = pageFixture(); state.nodes.search.props = { captureValue: true };
  await adapter.mount();
  const good = { nodeId: 'search', identity: captureIdentity(state.nodes.search), serializerVersion: 1 as const, value: 'A' };
  const captured = { schemaVersion: 1 as const, revision: 'older', controls: [good,
    { ...good, nodeId: 'gone', identity: 'whatever' }, { nodeId: 'main', identity: 'x', serializerVersion: 1 as const, value: 'y' }] };
  const result = await adapter.apply(state, presentation(captured, 'sidebar'));
  assert.deepEqual(native.restores[0].controls.map(c => c.nodeId), ['search'], 'only compatible controls in scope are sent');
  assert.deepEqual(result.resets.map(r => r.nodeId).sort(), ['gone', 'main']);
  native.restores.length = 0;
  const wrongIdentity = { ...captured, controls: [{ ...good, identity: 'changed identity' }] };
  assert.deepEqual((await adapter.apply({ ...state, revision: 'r3' }, presentation(wrongIdentity, 'sidebar'))).resets.map(r => r.reason.includes('incompatible')), [true]);
  assert.equal(native.restores.length, 0);
  // The adapter claims to restore nothing: the shell does not acknowledge a value that is still wrong.
  const real = native.call.bind(native);
  native.call = async envelope => { const out = JSON.parse(await real(envelope)); if (out.kind === 'restored') out.nodeIds = []; return JSON.stringify(out); };
  const partial = await adapter.apply({ ...state, revision: 'r4' }, presentation(captured, 'sidebar'));
  assert.ok(partial.resets.some(r => r.nodeId === 'search' && /did not restore/.test(r.reason)), JSON.stringify(partial.resets));
});
test('F5: an adapter without state capture reports every captured control as not restored instead of pretending', async () => {
  const { adapter } = await isolated(false);
  const state = pageFixture(); state.nodes.search.props = { captureValue: true };
  await adapter.mount();
  const captured = { schemaVersion: 1 as const, revision: 'older', controls: [{ nodeId: 'search', identity: captureIdentity(state.nodes.search), serializerVersion: 1 as const, value: 'A' }] };
  const result = await adapter.apply(state, presentation(captured));
  assert.deepEqual(result.resets.map(r => [r.nodeId, /does not restore/.test(r.reason)]), [['search', true]]);
});
