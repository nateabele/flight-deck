import test from 'node:test';
import assert from 'node:assert/strict';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
import { reduce } from '../src/engine/reduce.ts';
test('sidebar edit preserves main and the input state', () => {
  const old = pageFixture();
  const before = structuredClone(old);
  const next = reduce(old, setPropsCommand(old, 'sidebar', { width: 240 }));
  assert.deepEqual(next.nodes.main, old.nodes.main);
  assert.equal(next.nodes.sidebar.props.width, 240);
  assert.deepEqual(old, before);
  assert.notEqual(next.revision, old.revision);
});
import { hashJson, canonical, hashScope } from '../src/engine/hash.ts';
import { validateDocument, CanvasError } from '../src/engine/model.ts';
import type { Operation } from '../src/engine/protocol.ts';
function apply(operations: Operation[], scopeId = 'page') {
  const old = pageFixture();
  return () => reduce(old, { ...setPropsCommand(old, 'sidebar', {}), scopeId, operations });
}
for (const [name, operations, code, scope] of [
  ['duplicate ID', [{ op: 'insert', parentId: 'page', beforeId: null, node: { id: 'main', type: 'text', props: { text: 'x' }, children: [] } }], 'identity'],
  ['cycle', [{ op: 'move', nodeId: 'sidebar', parentId: 'search', beforeId: null }], 'cycle'],
  ['missing anchor', [{ op: 'move', nodeId: 'main', parentId: 'sidebar', beforeId: 'absent' }], 'missing-anchor'],
  ['root removal', [{ op: 'remove', nodeId: 'page' }], 'root'],
  ['scope escape', [{ op: 'setProps', nodeId: 'main', set: {}, unset: [] }], 'scope', 'sidebar'],
] as [string, Operation[], string, string?][]) {
  test(`rejects ${name}`, () => assert.throws(apply(operations, scope), (e: unknown) => e instanceof CanvasError && e.code === code));
}
test('stale base and wrong branch refuse without changes', () => {
  const old = pageFixture(), command = setPropsCommand(old, 'sidebar', {});
  for (const patch of [{ baseRevision: 'old' }, { branchId: 'other' }]) assert.throws(() => reduce(old, { ...command, ...patch }));
});
test('invalid later operation is atomic', () => {
  const old = pageFixture(), before = structuredClone(old);
  const command = setPropsCommand(old, 'sidebar', { nested: { value: 2 } });
  command.operations.push({ op: 'remove', nodeId: 'absent' });
  assert.throws(() => reduce(old, command)); assert.deepEqual(old, before);
});
test('deleted descendants become tombstones and cannot be reused', () => {
  const old = pageFixture();
  const next = reduce(old, { ...setPropsCommand(old, 'sidebar', {}), scopeId: 'page', operations: [{ op: 'remove', nodeId: 'sidebar' }] });
  assert.deepEqual(next.tombstones, ['search', 'sidebar']);
  assert.throws(() => reduce(next, { ...setPropsCommand(next, 'page', {}), operations: [{ op: 'insert', parentId: 'page', beforeId: null, node: old.nodes.search }] }));
});
test('text edits, insertion and moves preserve stable identity', () => {
  const next = apply([{ op: 'text', nodeId: 'main', text: '$&' }, { op: 'move', nodeId: 'search', parentId: 'page', beforeId: 'main' }])();
  assert.equal(next.nodes.main.props.text, '$&'); assert.deepEqual(next.nodes.page.children, ['sidebar', 'search', 'main']);
  const inserted = reduce(next, { ...setPropsCommand(next, 'page', {}), operations: [{ op: 'insert', parentId: 'page', beforeId: null, node: { id: 'new', type: 'text', props: { text: 'new' }, children: [] } }] });
  assert.equal(inserted.nodes.new.id, 'new');
});
test('invalid graphs and malformed text nodes are rejected', () => {
  const state = pageFixture(); state.nodes.main.children.push('page'); assert.throws(() => validateDocument(state));
  assert.throws(apply([{ op: 'setProps', nodeId: 'main', set: { text: 42 }, unset: [] }]));
});
test('canonical hashing is key-order independent, finite and scope-local', () => {
  assert.equal(hashJson({ z: 1, a: 2 }), hashJson({ a: 2, z: 1 }));
  assert.equal(canonical(-0), canonical(0));
  assert.throws(() => hashJson(NaN)); assert.throws(() => hashJson(Infinity));
  const old = pageFixture(); const next = reduce(old, setPropsCommand(old, 'sidebar', { width: 240 }));
  assert.equal(hashScope(old, 'main'), hashScope(next, 'main'));
  assert.notEqual(hashScope(old, 'page'), hashScope(next, 'page'));
});
