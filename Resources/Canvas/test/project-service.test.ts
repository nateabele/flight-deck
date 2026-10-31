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
  const { StreamSession } = await import('../src/stream/producer.ts');
  const stream = new StreamSession({ head: () => engine.head, committed: id => engine.committedEvent(id), async commit(command) { const ack = await engine.submit(command as never); return { ...ack, revision: engine.head.revision }; } });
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
  assert.equal(host.bundle.lastSeq, 2); assert.ok(service.approximationLabel?.includes('Approximation'));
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
    engine: {} as never, host: {} as never, canvasId: 'canvas-a', actorId: 'p', scopeId: () => 'root' });
  await assert.rejects(refused.handle({ kind: 'project.discover' }), code('project_foreign'));
  void service;
});
