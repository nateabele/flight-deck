import test from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson, hashScope } from '../src/engine/hash.ts';
import { hashBytes } from '../src/host/storage.ts';
import { discoverProject } from '../src/project/discover.ts';
import { AdapterChannel, FixtureWebAdapter, adapterResource, capabilitiesFor, mountInShell, selectAdapter } from '../src/project/adapter.ts';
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
  const fixture = new FixtureWebAdapter({ post() {} });
  assert.throws(() => mountInShell(fixture), refusal('isolation_required'));
  assert.doesNotThrow(() => mountInShell({ capabilities: capabilitiesFor('builtin-kit') } as never));
});
test('the adapter channel drops anything not from the registered frame, origin and nonce, or not a bounded known message', () => {
  const frame = {}, sent: unknown[] = [];
  const channel = new AdapterChannel({ source: frame, origin: 'null', nonce: 'n-1', maxBytes: 4096, post: m => sent.push(m) });
  const ok = (data: unknown, over: Partial<{ source: unknown; origin: string }> = {}) => channel.accept({ source: frame, origin: 'null', data, ...over } as never);
  const base = { channel: 'canvas-project-1', nonce: 'n-1' };
  assert.deepEqual(ok({ ...base, kind: 'ready' }), { ok: true, message: { kind: 'ready' } });
  assert.deepEqual(ok({ ...base, kind: 'applied', revision: 'r1' }), { ok: true, message: { kind: 'applied', revision: 'r1' } });
  assert.deepEqual(ok({ ...base, kind: 'selection', nodeId: 'save', revision: 'r1' }).ok, true);
  assert.equal(ok({ ...base, kind: 'ready' }, { source: {} }).ok, false);
  assert.deepEqual(ok({ ...base, kind: 'ready' }, { origin: 'https://evil.example' }), { ok: false, reason: 'origin' });
  assert.deepEqual(ok({ ...base, nonce: 'other', kind: 'ready' }), { ok: false, reason: 'nonce' });
  assert.deepEqual(ok({ channel: 'x', nonce: 'n-1', kind: 'ready' }), { ok: false, reason: 'schema' });
  // Project code cannot name a native effect, comment, send, or any kind outside the allowlist.
  for (const kind of ['native.send', 'feedback.send', 'bridge', 'apply', 'deliveryIntent', '__proto__']) assert.deepEqual(ok({ ...base, kind, text: 'x' }), { ok: false, reason: 'schema' }, kind);
  assert.equal(ok({ ...base, kind: 'error', message: 'x'.repeat(5000) }).ok, false);
  assert.deepEqual(ok({ ...base, kind: 'applied', revision: 'r1', extra: 1 }), { ok: false, reason: 'schema' });
  const polluted = JSON.parse('{"channel":"canvas-project-1","nonce":"n-1","kind":"applied","revision":"r","__proto__":{"x":1}}');
  assert.equal(ok(polluted).ok, false);
  assert.deepEqual(ok('not an object'), { ok: false, reason: 'schema' });
  assert.deepEqual(ok({ ...base, kind: 'error', message: 'y'.repeat(3000) + '"'.repeat(2000) }), { ok: false, reason: 'size' });
});
test('host messages are data-only, nonce-bound and bounded', () => {
  const sent: unknown[] = [];
  const channel = new AdapterChannel({ source: {}, origin: 'null', nonce: 'n-1', maxBytes: 2048, post: m => sent.push(m) });
  channel.send({ kind: 'dispose' });
  assert.deepEqual(sent, [{ channel: 'canvas-project-1', nonce: 'n-1', kind: 'dispose' }]);
  assert.throws(() => channel.send({ kind: 'apply', state: { f() {} } } as never), refusal('adapter_message'));
  assert.throws(() => channel.send({ kind: 'apply', state: 'x'.repeat(3000) } as never), refusal('adapter_message'));
  assert.throws(() => channel.send({ kind: 'native.send' } as never), refusal('adapter_message'));
  assert.equal(sent.length, 1);
});
test('the fixture adapter implements the full adapter interface through the channel only', async () => {
  const messages: unknown[] = [];
  const adapter = new FixtureWebAdapter({ post: (m: unknown) => messages.push(m) });
  assert.equal(adapter.capabilities.fidelity, 'fixture'); assert.match(adapter.capabilities.approximationLabel!, /fixture/i);
  await adapter.mount({ nonce: 'n-1' });
  const state = pageFixture();
  assert.deepEqual(await adapter.apply(state), { deferred: false, resets: [], revision: state.revision });
  assert.deepEqual(await adapter.resolveElement('search'), { nodeId: 'search', bounds: null });
  assert.equal(await adapter.resolveElement('absent'), null);
  const snapshot = await adapter.captureState(state.revision, 'page');
  assert.deepEqual(snapshot, { schemaVersion: 1, revision: state.revision, controls: [] });
  await assert.rejects(adapter.captureState('other-revision', 'page'), /revision/);
  await adapter.restoreState(snapshot, 'page');
  await adapter.dispose();
  await assert.rejects(adapter.apply(state), refusal('adapter_disposed'));
  assert.ok(messages.length >= 3, 'every operation crossed the validated channel');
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
