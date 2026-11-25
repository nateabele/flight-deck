import test from 'node:test';
import assert from 'node:assert/strict';
import { validateKitNode } from '../src/kit/catalog.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { semanticNodeReferences, captureDependencies, emptyDependencies, danglingReferences } from '../src/engine/dependencies.ts';
import { compDocument, openComp, declaration, rootProps } from './fixtures/comp.ts';
import type { Command, DocumentState, Json } from '../src/engine/protocol.ts';

// `navigate: <screenId>` makes an activatable control a flow link. It is validated like the other node references: the kit refuses it on
// controls that are not activated, the render plan refuses a target that is not a screen of the document, and checkpoints treat it as
// a reference (a missing target is a dependency conflict, never silently dropped).
const withNavigate = (to: Json, base = compDocument()): DocumentState => { base.nodes['home-go'].props.navigate = to; Object.assign(base.nodes.root.props, declaration()); return base; };
const setProp = (state: DocumentState, nodeId: string, set: Record<string, Json>, eventId = 'nav-' + nodeId): Command => ({ eventId, actorId: 'producer', scopeId: 'root', branchId: state.branchId, baseRevision: state.revision, transactionId: eventId,
  operations: [{ op: 'setProps', nodeId, set, unset: [] }] });
const node = (type: string, props: Record<string, Json>) => ({ id: 'n', type, props, children: [] });

test('navigate is accepted exactly on the activatable controls: Button, ListRow, TableRow and Segment', () => {
  for (const type of ['Button', 'ListRow', 'TableRow', 'Segment']) assert.doesNotThrow(() => validateKitNode(node(type, { navigate: 'settings' })), type);
  for (const type of ['Text', 'TextField', 'Toggle', 'VStack', 'Label', 'RadioButton', 'Sheet']) assert.throws(() => validateKitNode(node(type, { navigate: 'settings' })), /unsupported_prop: n\.navigate/, type);
});

test('navigate must be a plain id string', () => {
  for (const bad of [1, true, '', 'has space', { to: 'settings' }, ['settings']]) assert.throws(() => validateKitNode(node('Button', { navigate: bad as Json })), /invalid_prop: n\.navigate/, JSON.stringify(bad));
});

test('the render plan accepts a declared screen and draws it as data-kit-navigate', () => {
  const plan = createRenderPlan(withNavigate('settings'));
  assert.equal(plan.nodes.get('home-go')!.props.attributes['data-kit-navigate'], 'settings');
  assert.equal(plan.nodes.get('home-title')!.props.attributes['data-kit-navigate'], undefined);
});

test('the render plan refuses a target that is not a declared screen', () => {
  assert.throws(() => createRenderPlan(withNavigate('nowhere')), /invalid_navigate: home-go -> nowhere/);
  assert.throws(() => createRenderPlan(withNavigate('home-title')), /invalid_navigate: home-go -> home-title/, 'a node that is not declared as a screen');
  const undeclared = compDocument(); undeclared.nodes['home-go'].props.navigate = 'settings';
  assert.throws(() => createRenderPlan(undeclared), /invalid_navigate/, 'without declared screens only the document itself is a screen');
  const root = compDocument(); root.nodes['home-go'].props.navigate = 'root';
  assert.doesNotThrow(() => createRenderPlan(root));
});

test('set-prop through the engine: a declared screen draws; a bad target is refused at the render and checkpoint boundary, like every kit prop', async () => {
  const { engine } = await openComp(undefined, undefined, { preflight: (state: DocumentState) => { createRenderPlan(state); } });
  await engine.submit(rootProps(engine.state, declaration()));
  await engine.submit(setProp(engine.state, 'home-go', { navigate: 'settings' }));
  assert.equal(createRenderPlan(engine.state).nodes.get('home-go')!.props.attributes['data-kit-navigate'], 'settings');
  await engine.submit(setProp(engine.state, 'home-go', { navigate: 'nowhere' }, 'bad'));
  assert.throws(() => createRenderPlan(engine.state), /invalid_navigate: home-go -> nowhere/, 'the renderer refuses it and keeps its last good screen');
  await assert.rejects(engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'producer', checkpointId: 'cp', scopeId: 'root', expectedRevision: engine.state.revision, label: 'cp', parentCheckpointId: null, capture: null }), /invalid_navigate/);
});

test('a declared screen cannot be removed while the document is valid: removal is refused, so a navigate can never dangle in the live tree', async () => {
  const { engine } = await openComp(undefined, undefined, { preflight: (state: DocumentState) => { createRenderPlan(state); } });
  await engine.submit(rootProps(engine.state, declaration()));
  await engine.submit(setProp(engine.state, 'home-go', { navigate: 'settings' }));
  const before = engine.state;
  await assert.rejects(engine.submit({ eventId: 'rm', actorId: 'producer', scopeId: 'root', branchId: before.branchId, baseRevision: before.revision, transactionId: 'rm', operations: [{ op: 'remove', nodeId: 'settings' }] }));
  assert.deepEqual(engine.state, before);
});

test('navigate is a node reference for checkpoints: captured as an edge, and a target that no longer exists is a missing reference', () => {
  const state = withNavigate('settings');
  assert.deepEqual(semanticNodeReferences(state.nodes['home-go']), ['settings']);
  assert.deepEqual(semanticNodeReferences(state.nodes['home-go'], 1), [], 'recorded v1 captures keep their original semantics');
  assert.deepEqual(captureDependencies(state, 'root', emptyDependencies()).nodeReferences, [{ from: 'home-go', to: 'settings' }]);
  assert.deepEqual(captureDependencies(state, 'home', emptyDependencies()).nodeReferences, [{ from: 'home-go', to: 'settings' }]);
  delete state.nodes.settings; state.nodes.root.children = ['home'];
  assert.equal(danglingReferences(state).length, 1);
  assert.throws(() => captureDependencies(state, 'home', emptyDependencies()), /missing cross-node reference settings/);
});
