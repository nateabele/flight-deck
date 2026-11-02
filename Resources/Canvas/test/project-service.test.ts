import test from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { ProjectService, isProjectKind } from '../src/project/service.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';
import { memoryProject, webProject, swiftProject } from './fixtures/project.ts';
import type { Files } from './fixtures/project.ts';

async function rig(files: Files = webProject, modified: Record<string, number> = {}) {
  const host = new MemoryCanvasHost(), project = memoryProject(files, { modified });
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: pageFixture(), sessionId: 'session-a' });
  const service = new ProjectService({ reader: project.reader, engine, host, canvasId: 'canvas-a', actorId: 'producer', scopeId: () => engine.head.rootId });
  return { host, engine, service, project };
}
const code = (c: string) => (e: unknown) => (e as { code?: string }).code === c;

test('only project and html kinds are routed to the project service', () => {
  for (const kind of ['project.discover', 'project.component', 'project.tokens', 'project.recipe', 'project.register', 'project.adapter', 'html.analyze']) assert.ok(isProjectKind(kind), kind);
  for (const kind of ['checkpoint.list', 'annotation.create', undefined, 3]) assert.ok(!isProjectKind(kind), String(kind));
});
test('discover returns the compact manifest, and a second discovery is warm', async () => {
  const { service } = await rig();
  const cold = await service.handle({ kind: 'project.discover' }) as { compact: string; hash: string; stats: { read: number; reused: number }; platform: string };
  assert.equal(cold.platform, 'web'); assert.match(cold.hash, /^[0-9a-f]{64}$/); assert.ok(cold.compact.includes('MetricCard'));
  assert.equal(cold.stats.read, 10);
  const warm = await service.handle({ kind: 'project.discover' }) as typeof cold;
  assert.equal(warm.stats.read, 0); assert.equal(warm.stats.reused, 10); assert.equal(warm.hash, cold.hash);
});
test('interfaces and tokens are queried on demand and need a discovered manifest', async () => {
  const { service } = await rig();
  await assert.rejects(service.handle({ kind: 'project.component', name: 'Button' }), code('manifest_required'));
  await service.handle({ kind: 'project.discover' });
  const button = await service.handle({ kind: 'project.component', name: 'Button' }) as { props: { name: string }[] };
  assert.deepEqual(button.props.map(p => p.name), ['label', 'variant', 'onClick']);
  await assert.rejects(service.handle({ kind: 'project.component', name: 'Nope' }), code('unknown_component'));
  const tokens = await service.handle({ kind: 'project.tokens', prefix: 'color.' }) as { tokens: { name: string }[]; kitProps: { accent?: string } };
  assert.deepEqual(tokens.tokens.map(t => t.name), ['color.accent', 'color.text']); assert.equal(tokens.kitProps.accent, '#ff375f');
  await assert.rejects(service.handle({ kind: 'project.tokens', limit: 0 } as never), code('project_query'));
  await assert.rejects(service.handle({ kind: 'project.component' } as never), code('project_query'));
});
test('a native recipe becomes a compact add record that applies', async () => {
  const { service, engine } = await rig(swiftProject);
  await service.handle({ kind: 'project.discover' });
  const out = await service.handle({ kind: 'project.recipe', name: 'SettingsPane', prefix: 'pane' }) as { node: { id: string; type: string } };
  assert.equal(out.node.type, 'VStack');
  const { StreamSession, engineBind } = await import('../src/stream/producer.ts');
  const stream = new StreamSession({ head: () => engine.head, committed: id => engine.committedEvent(id), bind: engineBind(engine), async commit(command) { const ack = await engine.submit(command as never); return { ...ack, revision: engine.head.revision }; } });
  const reply = await stream.write(new TextEncoder().encode(JSON.stringify({ id: 'native-1', ops: [{ op: 'add', to: engine.head.rootId, ...out.node }] }) + '\n'));
  assert.equal(reply.results[0].status, 'committed');
});
test('registering project files makes immutable resources with exact refs, idempotently', async () => {
  const { service, host } = await rig();
  await service.handle({ kind: 'project.discover' });
  const first = await service.handle({ kind: 'project.register', tokens: ['src/theme.css'], components: ['Button'] }) as { refs: { resourceId: string; version: string; hash: string }[] };
  assert.deepEqual(first.refs.map(r => r.resourceId), ['project.component:Button', 'project.tokens:src/theme.css']);
  const seq = host.bundle.lastSeq;
  const again = await service.handle({ kind: 'project.register', tokens: ['src/theme.css'], components: ['Button'] }) as typeof first;
  assert.deepEqual(again.refs, first.refs); assert.equal(host.bundle.lastSeq, seq, 'a retry commits nothing new');
  await assert.rejects(service.handle({ kind: 'project.register', tokens: ['nope.css'] }), code('unknown_resource'));
});
test('adapter selection is explicit, records the manifest and adapter as resources, and labels approximations', async () => {
  const { service, host } = await rig();
  const builtin = await service.handle({ kind: 'project.adapter', adapter: 'builtin-kit' }) as { label: string | null; refs: unknown[] };
  assert.equal(builtin.label, null); assert.deepEqual(builtin.refs, []); assert.equal(host.bundle.lastSeq, 0, 'the default records nothing');
  await assert.rejects(service.handle({ kind: 'project.adapter', adapter: 'project-tokens', manifestHash: 'f'.repeat(64) }), code('manifest_required'));
  const discovered = await service.handle({ kind: 'project.discover' }) as { hash: string };
  await assert.rejects(service.handle({ kind: 'project.adapter', adapter: 'project-tokens', manifestHash: 'e'.repeat(64) }), code('manifest_changed'));
  const chosen = await service.handle({ kind: 'project.adapter', adapter: 'project-tokens', manifestHash: discovered.hash }) as { label: string; refs: { resourceId: string }[]; capabilities: { approximation: boolean } };
  assert.match(chosen.label, /approximation/i); assert.equal(chosen.capabilities.approximation, true);
  assert.deepEqual(chosen.refs.map(r => r.resourceId), ['project.adapter', 'project.manifest']);
  assert.equal(host.bundle.lastSeq, 3); assert.ok(service.approximationLabel?.includes('Approximation'));   // manifest, adapter, durable selection
  const seq = host.bundle.lastSeq;
  await service.handle({ kind: 'project.adapter', adapter: 'project-tokens', manifestHash: discovered.hash });
  assert.equal(host.bundle.lastSeq, seq);
  await assert.rejects(service.handle({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: discovered.hash, confirm: true }), code('adapter_unavailable'));
  // Choosing the default again clears the approximation label.
  await service.handle({ kind: 'project.adapter', adapter: 'builtin-kit' });
  assert.equal(service.approximationLabel, null);
});
test('html.analyze reports the script boundary without touching the canvas', async () => {
  const { service, host } = await rig();
  const out = await service.handle({ kind: 'html.analyze', html: '<!doctype html><script>1</script><b onclick=x>' }) as { mode: string; blockedBy: string[]; scriptsRun: boolean; reload: string };
  assert.deepEqual([out.mode, out.blockedBy, out.scriptsRun, out.reload], ['document', ['script', 'handler'], false, 'on-change']);
  await assert.rejects(service.handle({ kind: 'html.analyze', html: 'x'.repeat(300000) }), code('html_too_large'));
  assert.equal(host.bundle.lastSeq, 0);
});
test('a host refusal of the project root is a refusal, not an empty project', async () => {
  const { service } = await rig();
  const refused = new ProjectService({ reader: { async list() { throw Object.assign(new Error('moved'), { code: 'project_foreign' }); }, async read() { throw new Error('unused'); } },
    engine: { diagnostics: [] } as never, host: {} as never, canvasId: 'canvas-a', actorId: 'p', scopeId: () => 'root' });
  await assert.rejects(refused.handle({ kind: 'project.discover' }), code('project_foreign'));
  void service;
});
// R5: the selected adapter and its approximation label are journaled, so recovery restores what the user saw.
async function reopened(host: MemoryCanvasHost, files: Files = webProject) {
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: pageFixture(), sessionId: 'session-a' });
  return { engine, service: new ProjectService({ reader: memoryProject(files).reader, engine, host, canvasId: 'canvas-a', actorId: 'producer', scopeId: () => engine.head.rootId }) };
}
test('R5: a recovered canvas keeps the approximation label of the adapter that was selected, and a switch back clears it', async () => {
  const { service, host } = await rig();
  const discovered = await service.handle({ kind: 'project.discover' }) as { hash: string };
  await service.handle({ kind: 'project.adapter', adapter: 'project-tokens', manifestHash: discovered.hash });
  const label = service.approximationLabel;
  assert.match(label ?? '', /approximation/i);
  const afterRestart = await reopened(host);
  assert.equal(afterRestart.service.approximationLabel, label, 'the label is restored from the journal');
  assert.equal(afterRestart.service.selectedAdapter, 'project-tokens');
  await afterRestart.service.handle({ kind: 'project.adapter', adapter: 'builtin-kit' });
  assert.equal(afterRestart.service.approximationLabel, null);
  const again = await reopened(host);
  assert.equal(again.service.approximationLabel, null, 'an explicit switch back to the built-in kit is also durable');
  assert.equal(again.service.selectedAdapter, 'builtin-kit');
});
test('R5: the latest selection wins across recoveries, and choosing the current adapter again records nothing new', async () => {
  const { service, host } = await rig(swiftProject);
  const discovered = await service.handle({ kind: 'project.discover' }) as { hash: string };
  await service.handle({ kind: 'project.adapter', adapter: 'native-recipes', manifestHash: discovered.hash });
  const seq = host.bundle.lastSeq;
  await service.handle({ kind: 'project.adapter', adapter: 'native-recipes', manifestHash: discovered.hash });
  assert.equal(host.bundle.lastSeq, seq);
  await service.handle({ kind: 'project.adapter', adapter: 'builtin-kit' });
  await service.handle({ kind: 'project.adapter', adapter: 'native-recipes', manifestHash: discovered.hash });
  const afterRestart = await reopened(host, swiftProject);
  assert.match(afterRestart.service.approximationLabel ?? '', /not native execution/i);
});

// The isolated project adapter: explicit selection of a named build folder, never on its own.
import { adapterProjectFiles } from './fixtures/adapter-project.ts';
import type { IsolatedHost } from '../src/project/service.ts';
class FakeIsolatedHost implements IsolatedHost {
  available = true; activations: { dir: string; name: string }[] = []; bundles: ({ hash: string; files: { path: string; sha256: string; bytes: number }[] } | undefined)[] = []; deactivations = 0; failure: Error | null = null;
  async activate(dir: string, manifest: { name: string }, bundle?: { hash: string; files: { path: string; sha256: string; bytes: number }[] }) { if (this.failure) throw this.failure; this.activations.push({ dir, name: manifest.name }); this.bundles.push(bundle); }
  async deactivate() { this.deactivations++; }
}
async function isolatedRig(files: Files = adapterProjectFiles(), isolated = new FakeIsolatedHost()) {
  const host = new MemoryCanvasHost();
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: pageFixture(), sessionId: 'session-a' });
  const service = new ProjectService({ reader: memoryProject(files).reader, engine, host, canvasId: 'canvas-a', actorId: 'producer', scopeId: () => engine.head.rootId, isolated });
  const discovered = await service.handle({ kind: 'project.discover' }) as { hash: string };
  return { host, engine, service, isolated, hash: discovered.hash, files };
}
test('selecting the isolated adapter is explicit: confirmation, a named build folder, an offering host and a matching manifest', async () => {
  const { service, isolated, hash } = await isolatedRig();
  assert.equal(isolated.activations.length, 0, 'discovery never starts project code');
  const base = { kind: 'project.adapter', adapter: 'isolated-web', manifestHash: hash } as const;
  await assert.rejects(service.handle({ ...base, buildDir: 'bundle' }), code('confirmation_required'));
  await assert.rejects(service.handle({ ...base, confirm: true }), code('build_dir_required'));
  await assert.rejects(service.handle({ ...base, confirm: true, buildDir: '../outside' }), code('adapter_request'));
  await assert.rejects(service.handle({ ...base, confirm: true, buildDir: '/etc' }), code('adapter_request'));
  await assert.rejects(service.handle({ ...base, confirm: true, buildDir: 'src' }), code('project_not_found'), 'no fd-adapter.json there');
  await assert.rejects(service.handle({ ...base, manifestHash: 'e'.repeat(64), confirm: true, buildDir: 'bundle' }), code('manifest_changed'));
  assert.equal(isolated.activations.length, 0);
  const none = await isolatedRig(adapterProjectFiles(), Object.assign(new FakeIsolatedHost(), { available: false }));
  await assert.rejects(none.service.handle({ ...base, manifestHash: none.hash, confirm: true, buildDir: 'bundle' }), code('adapter_unavailable'));
  assert.equal(service.selectedAdapter, 'builtin-kit');
});
test('a build folder without a valid adapter manifest, or with a link in it, is refused before anything runs', async () => {
  for (const [name, files] of [
    ['invalid manifest', { ...adapterProjectFiles(), 'bundle/fd-adapter.json': '{"schemaVersion":2}' }],
    ['bad fixture path', { ...adapterProjectFiles(), 'bundle/fd-adapter.json': JSON.stringify({ schemaVersion: 1, name: 'x', fixtures: [{ path: '/../x', status: 200, contentType: 'text/plain', file: 'a.txt' }] }) }],
    ['symlink in the build', { ...adapterProjectFiles(), 'bundle/link.js': { symlink: true } as const }],
  ] as [string, Files][]) {
    const { service, isolated, hash } = await isolatedRig(files);
    await assert.rejects(service.handle({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: hash, confirm: true, buildDir: 'bundle' }), (e: { code?: string }) => e.code === 'adapter_manifest' || e.code === 'adapter_bundle', name);
    assert.equal(isolated.activations.length, 0, name);
  }
});
test('selection mounts once, pins the manifest, build bytes and adapter as resources, and records the choice durably', async () => {
  const { service, isolated, hash, host } = await isolatedRig();
  const out = await service.handle({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: hash, confirm: true, buildDir: 'bundle' }) as { label: string; refs: { resourceId: string; version: string }[]; capabilities: { stateCapture: boolean; perControlHistory: boolean; runsProjectCode: boolean } };
  assert.deepEqual(isolated.activations, [{ dir: 'bundle', name: 'Orders dashboard' }]);
  assert.deepEqual(out.refs.map(r => r.resourceId), ['project.adapter', 'project.bundle', 'project.manifest']);
  assert.match(out.refs[0].version, /^isolated-web@[0-9a-f]{16}\+[0-9a-f]{16}$/);
  assert.deepEqual([out.capabilities.stateCapture, out.capabilities.perControlHistory, out.capabilities.runsProjectCode], [true, false, true]);
  assert.match(service.statusNote ?? '', /Orders dashboard.*isolated view/); assert.equal(service.approximationLabel, null);
  const seq = host.bundle.lastSeq;
  await service.handle({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: hash, confirm: true, buildDir: 'bundle' });
  assert.equal(host.bundle.lastSeq, seq, 'selecting the same build again records nothing new');
  const bundleBytes = [...host.blobs.values()].map(b => new TextDecoder().decode(b)).find(t => t.includes('"adapter.js"'));
  assert.ok(bundleBytes && bundleBytes.includes('"sha256"') && bundleBytes.includes('fixtures/orders.json'));
});
test('a failed mount records nothing; switching away unmounts; recovery never restarts project code', async () => {
  const { service, isolated, hash, host, files } = await isolatedRig();
  isolated.failure = new Error('did not load');
  await assert.rejects(service.handle({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: hash, confirm: true, buildDir: 'bundle' }), /did not load/);
  assert.equal(host.bundle.lastSeq, 0); assert.equal(service.selectedAdapter, 'builtin-kit');
  isolated.failure = null;
  await service.handle({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: hash, confirm: true, buildDir: 'bundle' });
  // The canvas recovers (engine reopened, service rebuilt): the selection and its note come back, the code does not run.
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: pageFixture(), sessionId: 'session-a' });
  const quiet = new FakeIsolatedHost();
  const recovered = new ProjectService({ reader: memoryProject(files).reader, engine, host, canvasId: 'canvas-a', actorId: 'producer', scopeId: () => engine.head.rootId, isolated: quiet });
  assert.equal(recovered.selectedAdapter, 'isolated-web'); assert.match(recovered.statusNote ?? '', /not running.*Select it again/); assert.equal(quiet.activations.length, 0);
  await recovered.handle({ kind: 'project.adapter', adapter: 'builtin-kit' });
  assert.equal(quiet.deactivations, 0, 'nothing was running to stop');
  assert.equal(recovered.statusNote, null);
  await service.handle({ kind: 'project.adapter', adapter: 'builtin-kit' });
  assert.equal(isolated.deactivations, 1);
});

test('F1: the exact pinned bundle (every file hash) is what the host is asked to mount, and it matches the recorded resource', async () => {
  const { service, isolated, hash } = await isolatedRig();
  const out = await service.handle({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: hash, confirm: true, buildDir: 'bundle' }) as { refs: { resourceId: string; version: string }[] };
  const pinned = isolated.bundles[0];
  assert.ok(pinned && pinned.files.length >= 5, 'the host was not given the pinned file list');
  assert.deepEqual(pinned.files.map(f => f.path), [...pinned.files.map(f => f.path)].sort());
  assert.ok(pinned.files.some(f => f.path === 'fd-adapter.json') && pinned.files.some(f => f.path === 'fixtures/orders.json') && pinned.files.every(f => /^[0-9a-f]{64}$/.test(f.sha256) && f.bytes > 0));
  assert.equal(out.refs.find(r => r.resourceId === 'project.bundle')!.version, `sha256:${pinned.hash.slice(0, 16)}`);
});
