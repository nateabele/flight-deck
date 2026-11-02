import test from 'node:test';
import assert from 'node:assert/strict';
import { reduce } from '../src/engine/reduce.ts';
import { hashScope } from '../src/engine/hash.ts';
import { createDocument } from '../src/engine/model.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { expandRecord, deltaRecord, generateStages, parseCompactRecord } from '../src/stream/compact.ts';
import type { CompactNode, CompactRecord } from '../src/stream/compact.ts';
import type { DocumentState } from '../src/engine/protocol.ts';

const context = (state: DocumentState) => ({ actorId: 'producer', scopeId: state.rootId, branchId: state.branchId, baseRevision: state.revision });
const apply = (state: DocumentState, record: CompactRecord) => reduce(state, expandRecord(record, context(state)));

test('add expands to explicit inserts, with the envelope filled from context and the record ID as event ID', () => {
  const state = createDocument('doc');
  const command = expandRecord({ id: 'r1', ops: [{ op: 'add', to: 'root', id: 'form', type: 'Form', props: { style: 'grouped' },
    kids: [{ id: 'name', type: 'TextField', props: { placeholder: 'Name' } }, 'Hello', { id: 'save', type: 'Button', props: { title: 'Save' } }] }] }, context(state));
  assert.equal(command.eventId, 'r1'); assert.equal(command.transactionId, 'r1');
  assert.equal(command.baseRevision, state.revision); assert.equal(command.actorId, 'producer');
  assert.deepEqual(command.operations.map(o => o.op === 'insert' ? `${o.parentId}<-${o.node.id}` : o.op),
    ['root<-form', 'form<-name', 'form<-form~1', 'form<-save']);
  const next = reduce(state, command);
  assert.deepEqual(next.nodes.form.children, ['name', 'form~1', 'save']);
  assert.equal(next.nodes['form~1'].type, 'text'); assert.equal(next.nodes['form~1'].props.text, 'Hello');
  createRenderPlan(next);
});
test('set, text, move, del and type expand to one operation each', () => {
  let state = apply(createDocument('doc'), { id: 'r0', ops: [
    { op: 'add', to: 'root', id: 'a', type: 'Button', props: { title: 'A' } }, { op: 'add', to: 'root', id: 'b', type: 'Button', props: { title: 'B' } },
    { op: 'add', to: 'root', id: 't', type: 'text', props: { text: 'x' } }] });
  state = apply(state, { id: 'r1', ops: [{ op: 'set', id: 'a', props: { title: 'A2', role: 'default' }, unset: [] }, { op: 'text', id: 't', text: '$&' },
    { op: 'move', id: 'b', to: 'root', before: 'a' }] });
  assert.equal(state.nodes.a.props.title, 'A2'); assert.equal(state.nodes.t.props.text, '$&'); assert.deepEqual(state.nodes.root.children, ['b', 'a', 't']);
  state = apply(state, { id: 'r2', ops: [{ op: 'type', id: 'b', type: 'PopUpButton' }, { op: 'del', id: 't' }] });
  assert.equal(state.nodes.b.type, 'PopUpButton'); assert.ok(state.tombstones.includes('t'));
});
test('records are validated strictly before they reach the engine', () => {
  for (const bad of [
    { id: '', ops: [{ op: 'del', id: 'a' }] }, { id: 'r', ops: [] }, { id: 'r' }, { id: 'r', ops: [{ op: 'frob', id: 'a' }] },
    { id: 'r', ops: [{ op: 'add', to: 'root', id: 'a', type: 'x', extra: 1 }] }, { id: 'r', ops: [{ op: 'set', id: 'a' }] },
    { id: 'r', ops: [{ op: 'del', id: 'a' }], operations: [] }, { id: 'r', ops: [{ op: 'add', to: 'root', id: 'a', type: 'text', props: { n: Infinity } }] },
  ]) assert.throws(() => parseCompactRecord(bad as unknown), { code: 'invalid_compact' }, JSON.stringify(bad));
});
test('expansion is bounded', () => {
  const kids = Array.from({ length: 3000 }, (_, i) => ({ id: `k${i}`, type: 'text', props: { text: 'x' } }));
  assert.throws(() => expandRecord({ id: 'r', ops: [{ op: 'add', to: 'root', id: 'big', type: 'VStack', kids }] }, context(createDocument('doc'))), /too many operations/);
});
test('a one-node delta is a single set operation', () => {
  const record = deltaRecord('edit-1', 'save', { title: 'Done' });
  assert.deepEqual(record, { id: 'edit-1', ops: [{ op: 'set', id: 'save', props: { title: 'Done' } }] });
  assert.deepEqual(deltaRecord('edit-2', 'save', { role: undefined, title: 'x' }).ops, [{ op: 'set', id: 'save', props: { title: 'x' }, unset: ['role'] }]);
});

const tree: CompactNode = { id: 'win', type: 'VStack', props: { gap: 8, padding: 12, appearance: 'dark' }, kids: [
  { id: 'title', type: 'Text', props: { text: 'Settings', style: 'title' } },
  { id: 'row', type: 'HStack', props: { gap: 4, alignment: 'center' }, kids: [
    { id: 'name', type: 'TextField', props: { placeholder: 'Name', width: 200 } },
    { id: 'save', type: 'Button', props: { title: 'Save', role: 'default', style: 'bordered' } }] },
  { id: 'note', type: 'Text', props: { text: 'Saved automatically', style: 'caption' } },
  { id: 'group', type: 'VStack', props: { gap: 2 }, kids: [{ id: 'check', type: 'Checkbox', props: { checked: true, accent: '#ff0000' } }] }] };
test('three-stage generation yields the same tree as one pass, in small valid transactions', () => {
  const onePass = apply(createDocument('doc'), { id: 'one', ops: [{ op: 'add', to: 'root', ...tree }] });
  const stages = generateStages(tree, { parent: 'root', prefix: 'gen' });
  assert.ok(stages.skeleton.length >= 1 && stages.content.length >= 1 && stages.polish.length >= 1);
  let state = createDocument('doc'); const seen: string[] = [];
  for (const [name, records] of Object.entries(stages)) for (const record of records) {
    state = apply(state, record); createRenderPlan(state);   // every intermediate document renders
    seen.push(name);
  }
  assert.deepEqual([...new Set(seen)], ['skeleton', 'content', 'polish']);
  assert.equal(hashScope(state, 'win'), hashScope(onePass, 'win'));
  // Skeleton stage inserts only containers carrying layout props.
  const skeleton = stages.skeleton.flatMap(r => r.ops);
  const layout = ['gap', 'padding', 'width', 'height', 'minWidth', 'minHeight', 'alignment', 'distribution'];
  assert.ok(skeleton.every(op => op.op === 'add' && op.kids === undefined && Object.keys(op.props ?? {}).every(key => layout.includes(key))));
  assert.equal(new Set(Object.values(stages).flat().map(r => r.id)).size, Object.values(stages).flat().length, 'record IDs are unique');
});
test('stage generation keeps mixed container and leaf sibling order', () => {
  const mixed: CompactNode = { id: 'm', type: 'VStack', kids: [{ id: 'c0', type: 'HStack', kids: [] }, { id: 'l1', type: 'Button', props: { title: '1' } }, { id: 'c1', type: 'HStack', kids: [{ id: 'x', type: 'Button', props: { title: 'x' } }] },
    { id: 'l2', type: 'Button', props: { title: '2' } }, { id: 'l3', type: 'Button', props: { title: '3' } }] };
  const onePass = apply(createDocument('doc'), { id: 'one', ops: [{ op: 'add', to: 'root', ...mixed }] });
  let state = createDocument('doc');
  for (const record of Object.values(generateStages(mixed, { parent: 'root', prefix: 'g' })).flat()) state = apply(state, record);
  assert.deepEqual(state.nodes.m.children, ['c0', 'l1', 'c1', 'l2', 'l3']);
  assert.equal(hashScope(state, 'm'), hashScope(onePass, 'm'));
});
test('__proto__ props and ids survive expansion as data', () => {
  const props = JSON.parse('{"__proto__":{"kept":true},"title":"x"}');
  const state = apply(createDocument('doc'), { id: 'r', ops: [{ op: 'add', to: 'root', id: 'p', type: 'Button', props }] });
  assert.ok(Object.hasOwn(state.nodes.p.props, '__proto__'));
});
test('container props that are neither layout nor visual polish arrive in the content stage', () => {
  const tree: CompactNode = { id: 'g', type: 'GroupBox', props: { title: 'Card', gap: 4, accent: '#ff0000' }, kids: [
    { id: 'seg', type: 'SegmentedControl', props: { value: 'a' }, kids: [{ id: 'seg-a', type: 'Segment', props: { text: 'A', value: 'a', selected: true } }] }] };
  const onePass = apply(createDocument('doc'), { id: 'one', ops: [{ op: 'add', to: 'root', ...tree }] });
  let state = createDocument('doc');
  for (const record of Object.values(generateStages(tree, { parent: 'root', prefix: 'g' })).flat()) { state = apply(state, record); createRenderPlan(state); }
  assert.deepEqual(state.nodes.g.props, onePass.nodes.g.props); assert.deepEqual(state.nodes.seg.props, { value: 'a' });
  assert.equal(hashScope(state, 'g'), hashScope(onePass, 'g'));
});
