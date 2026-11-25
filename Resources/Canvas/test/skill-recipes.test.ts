import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { CanvasEngine } from '../src/engine/commit.ts';
import type { EngineCommand } from '../src/engine/protocol.ts';
import { createDocument } from '../src/engine/model.ts';
import { reduce } from '../src/engine/reduce.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { ProjectService } from '../src/project/service.ts';
import { StreamSession, engineBind } from '../src/stream/producer.ts';
import { expandRecord } from '../src/stream/compact.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { memoryProject, swiftProject, webProject } from './fixtures/project.ts';
import { openComp, declaration, rootProps } from './fixtures/comp.ts';

// The skill recipes are what a producer copies. These tests run the examples as written.
const read = (name: string) => readFile(new URL(`../../CanvasSkill/${name}`, import.meta.url), 'utf8');
async function rig(files = webProject) {
  const host = new MemoryCanvasHost(), initial = createDocument('document-a');
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
  const service = new ProjectService({ reader: memoryProject(files).reader, engine, host, canvasId: 'canvas-a', actorId: 'producer', scopeId: () => engine.head.rootId });
  const session = new StreamSession({ head: () => engine.head, committed: id => engine.committedEvent(id), bind: engineBind(engine), async commit(command) { const ack = await engine.submit(command as EngineCommand); return { ...ack, revision: engine.head.revision }; } });
  return { engine, service, session };
}
const examples = (text: string) => [...text.matchAll(/canvas apply CANVAS_ID '(.*)'/g)].map(m => JSON.parse(m[1]));
test('the streaming example in commands.md commits both records, and the record table matches the verbs', async () => {
  const commands = await read('references/commands.md');
  const block = /canvas stream CANVAS_ID <<'EOF'\n([\s\S]*?)\nEOF/.exec(commands);
  assert.ok(block, 'stream example present');
  const { engine, session } = await rig();
  const reply = await session.write(new TextEncoder().encode(block![1] + '\n'));
  assert.deepEqual(reply.results.map(r => r.status), ['committed', 'committed']);
  assert.equal(engine.state.nodes.title.props.text, 'Account settings');
  for (const verb of ['add', 'set', 'text', 'move', 'del', 'type']) assert.ok(commands.includes(`| ${verb} |`), verb);
});
test('every kind of project query in project.md is accepted as written', async () => {
  const text = await read('references/project.md');
  const { service } = await rig();
  const discovered = await service.handle({ kind: 'project.discover' }) as { hash: string };
  let seen = 0;
  for (const example of examples(text)) {
    const command = JSON.parse(JSON.stringify(example).replace('"HASH"', JSON.stringify(discovered.hash)));
    if (command.kind === 'project.recipe' || command.adapter === 'isolated-web') continue;   // need a native project or a build folder; covered below
    const reply = await service.handle(command) as Record<string, unknown>;
    assert.ok(reply && typeof reply === 'object', command.kind); seen++;
  }
  assert.ok(seen >= 5, `only ${seen} examples ran`);
});
test('the native recipe example in project.md produces a node that applies as the text says', async () => {
  const text = await read('references/project.md');
  const recipe = examples(text).find(e => e.kind === 'project.recipe');
  assert.ok(recipe);
  const { service, session, engine } = await rig(swiftProject);
  await service.handle({ kind: 'project.discover' });
  const { node } = await service.handle(recipe) as { node: Record<string, unknown> };
  const reply = await session.write(new TextEncoder().encode(JSON.stringify({ id: 'pane-1', ops: [{ op: 'add', to: 'root', ...node }] }) + '\n'));
  assert.equal(reply.results[0].status, 'committed');
  createRenderPlan(engine.state);
});
test('the ManagedHTML example in project.md is a valid, renderable node', async () => {
  const text = await read('references/project.md');
  const json = /```json\n(\{"id":"legacy"[\s\S]*?\})\n```/.exec(text);
  assert.ok(json);
  const node = JSON.parse(json![1]) as { id: string; type: string; props: Record<string, never> };
  const state = createDocument('doc');
  const next = reduce(state, expandRecord({ id: 'r', ops: [{ op: 'add', to: 'root', ...node }] }, { actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: state.revision }));
  assert.doesNotThrow(() => createRenderPlan(next));
});
test('the stages example in commands.md commits as skeleton, content and polish', async () => {
  const commands = await read('references/commands.md');
  const block = /```json\n(\{"id":"screen-1","stages"[\s\S]*?\})\n```/.exec(commands);
  assert.ok(block, 'stages example present');
  const { engine, session } = await rig();
  const reply = await session.write(new TextEncoder().encode(block![1] + '\n'));
  assert.deepEqual(reply.results.map(r => r.status === 'committed' && r.stage), ['skeleton', 'content', 'polish']);
  assert.deepEqual(engine.state.nodes.save.props, { title: 'Save', role: 'default' });
  createRenderPlan(engine.state);
});
test('the isolated-web example in project.md selects a prebuilt build folder as written', async () => {
  const text = await read('references/project.md');
  const example = examples(text).find(e => e.adapter === 'isolated-web');
  assert.ok(example && example.confirm === true && example.buildDir === 'dist');
  const { adapterProjectFiles } = await import('./fixtures/adapter-project.ts');
  const host = new MemoryCanvasHost(), engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: createDocument('document-a'), sessionId: 'session-a' });
  const activations: string[] = [];
  const service = new ProjectService({ reader: memoryProject(adapterProjectFiles()).reader, engine, host, canvasId: 'canvas-a', actorId: 'producer', scopeId: () => engine.head.rootId,
    isolated: { available: true, async activate(dir) { activations.push(dir); }, async deactivate() {} } });
  const discovered = await service.handle({ kind: 'project.discover' }) as { hash: string };
  const out = await service.handle({ ...example, manifestHash: discovered.hash, buildDir: 'bundle' }) as { refs: unknown[] };   // the doc's "dist" is the folder name in a real project
  assert.deepEqual(activations, ['bundle']); assert.equal(out.refs.length, 3);
  const fm = JSON.parse(/```json\n(\{"schemaVersion":1,"name":"Orders dashboard"[\s\S]*?\})\n```/.exec(text)![1]);
  const { parseAdapterManifest } = await import('../src/project/adapter-manifest.ts');
  assert.doesNotThrow(() => parseAdapterManifest(new TextEncoder().encode(JSON.stringify(fm))));
});

test('the flow examples in kit.md make a control navigate, as written', async () => {
  const text = await read('references/kit.md');
  const { engine } = await openComp();
  await engine.submit(rootProps(engine.state, declaration()));
  const apply = examples(text).find(e => JSON.stringify(e).includes('"navigate"'));
  assert.ok(apply, 'a canvas apply example sets navigate');
  await engine.submit(JSON.parse(JSON.stringify(apply).replace('REVISION_FROM_STATUS', engine.state.revision)));
  assert.equal(engine.state.nodes['home-go'].props.navigate, 'settings');
  assert.equal(createRenderPlan(engine.state).nodes.get('home-go')!.props.attributes['data-kit-navigate'], 'settings');
  const record = JSON.parse(/\{"id":"flow-1","ops":\[.*?\]\}/.exec(text)![0]);
  const next = reduce(engine.state, expandRecord({ ...record, ops: [{ op: 'set', id: 'home-go', props: { navigate: 'home' } }] }, { actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: engine.state.revision }));
  assert.equal(next.nodes['home-go'].props.navigate, 'home');
  assert.deepEqual(record.ops, [{ op: 'set', id: 'home-go', props: { navigate: 'settings' } }], 'the stream form in the text is the same edit');
});
