import test from 'node:test';
import assert from 'node:assert/strict';
import { reduce } from '../src/engine/reduce.ts';
import { hashScope, hashJson } from '../src/engine/hash.ts';
import { validateDocument } from '../src/engine/model.ts';
import { createDocument } from '../src/engine/model.ts';
import type { Command, DocumentState, Json, Operation } from '../src/engine/protocol.ts';
import { oracleReduce, oracleHashScope, oracleValidate } from './fixtures/oracle.ts';
// The optimized reduce is held to the one it replaced (test/fixtures/oracle.ts, the code as of 7a185d69): for every command
// of a long random history, mixed operations and deliberately bad ones, both either refuse with the same error or produce
// documents with identical bytes, identical revisions, and identical tree hashes for every node.
function rng(seed: number) { let s = seed >>> 0; return () => { s = (s + 0x6D2B79F5) >>> 0; let t = s; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
const TYPES = ['VStack', 'HStack', 'Button', 'TextField', 'text', 'Card'];
function genesis(): DocumentState {
  const doc = createDocument('document-a');
  return { ...doc, rootId: 'page', nodes: { page: { id: 'page', type: 'VStack', props: {}, children: [] } } };
}
function describe(error: unknown) {
  const e = error as { code?: string; message?: string; constructor: { name: string } };
  return { name: e.constructor.name, code: e.code ?? null, message: e.message };
}
function attempt<T>(work: () => T): { ok: true; value: T } | { ok: false; error: ReturnType<typeof describe> } {
  try { return { ok: true, value: work() }; } catch (error) { return { ok: false, error: describe(error) }; }
}
function randomProps(next: () => number, id: string): Record<string, Json> {
  const props: Record<string, Json> = {};
  const pick = Math.floor(next() * 5);
  if (pick === 0) props.label = `L-${id}-é😀`;
  if (pick === 1) props.gap = Math.floor(next() * 40) - 5;
  if (pick === 2) { props.nested = { list: [1, 2.5, -0, null, true, { deep: 'x' }], 'kéy': 'v' }; }
  if (pick === 3) Object.defineProperty(props, '__proto__', { value: { owned: id }, enumerable: true, configurable: true, writable: true });
  return props;
}
function randomCommand(next: () => number, state: DocumentState, step: number, retired: string[]): Command {
  const ids = Object.keys(state.nodes), any = () => ids[Math.floor(next() * ids.length)];
  const maybeBad = (good: string) => {
    const roll = next();
    if (roll < 0.05) return 'ghost-' + Math.floor(next() * 3);
    if (roll < 0.08 && retired.length) return retired[Math.floor(next() * retired.length)];
    return good;
  };
  const scopeId = next() < 0.75 ? state.rootId : maybeBad(any());
  const operations: Operation[] = [];
  const count = 1 + Math.floor(next() * 4);
  for (let i = 0; i < count; i++) {
    const roll = next();
    if (roll < 0.28) {
      const type = TYPES[Math.floor(next() * TYPES.length)];
      const id = next() < 0.06 && retired.length ? retired[0] : `n${step}_${i}`;
      const props = type === 'text' ? (next() < 0.9 ? { text: `t${step}` } : { text: 5 as unknown as Json }) : randomProps(next, id);
      const anchor = next() < 0.3 ? maybeBad(any()) : null;
      operations.push({ op: 'insert', parentId: maybeBad(any()), beforeId: anchor, node: { id, type, props, children: next() < 0.03 ? ['x'] : [] } });
    } else if (roll < 0.42) operations.push({ op: 'setProps', nodeId: maybeBad(any()), set: randomProps(next, 'p'), unset: next() < 0.4 ? ['label', 'gap', 'nested'] : [] });
    else if (roll < 0.50) operations.push({ op: 'text', nodeId: maybeBad(any()), text: `s${step}-${i}` });
    else if (roll < 0.58) operations.push({ op: 'setType', nodeId: maybeBad(any()), type: TYPES[Math.floor(next() * TYPES.length)] });
    else if (roll < 0.80) operations.push({ op: 'move', nodeId: maybeBad(any()), parentId: maybeBad(any()), beforeId: next() < 0.3 ? maybeBad(any()) : null });
    else if (roll < 0.90) operations.push({ op: 'remove', nodeId: maybeBad(any()) });
    else {
      // The document's screens declaration lives on the root: declare, break, or clear it.
      const target = ids.filter(id => id !== state.rootId && state.nodes[id].type !== 'text');
      const set: Record<string, Json> = next() < 0.5 && target.length
        ? { screens: [{ id: target[0], label: 'First' }], viewports: [{ id: 'phone', profile: 'Phone', width: 390, height: 844 }] }
        : next() < 0.5 ? { screens: [{ id: 'nowhere', label: 'X' }], viewports: [] } : { defaultScreen: 'nope' };
      operations.push({ op: 'setProps', nodeId: state.rootId, set, unset: next() < 0.5 ? ['screens', 'viewports', 'defaultScreen'] : [] });
    }
  }
  return { eventId: `e${step}`, actorId: 'actor', scopeId, branchId: next() < 0.02 ? 'other' : state.branchId, baseRevision: next() < 0.02 ? 'stale' : state.revision, transactionId: `t${step}`, operations };
}
function sameDocument(a: DocumentState, b: DocumentState, label: string) {
  assert.equal(JSON.stringify(a), JSON.stringify(b), `${label}: documents differ`);
  assert.equal(a.revision, b.revision, `${label}: revision`);
}
for (const seed of [1, 2, 3, 4, 5, 6, 7, 8]) {
  test(`reduce equals the pre-optimization reduce over a random history (seed ${seed}): same refusals, same bytes, same hashes at every step`, () => {
    const next = rng(seed);
    let fast = genesis(), slow = genesis();
    const retired: string[] = [];
    let accepted = 0, refused = 0;
    const codes = new Set<string>();
    for (let step = 0; step < 450; step++) {
      const command = randomCommand(next, slow, step, retired);
      const o = attempt(() => oracleReduce(slow, structuredClone(command))), n = attempt(() => reduce(fast, structuredClone(command)));
      assert.deepEqual(n.ok ? 'ok' : n.error, o.ok ? 'ok' : o.error, `step ${step}: ${JSON.stringify(command.operations.map(x => x.op))}`);
      if (!o.ok || !n.ok) { refused++; codes.add(`${(o as { error: { code: string | null } }).error.code ?? (o as { error: { name: string } }).error.name}`); sameDocument(fast, slow, `step ${step} after refusal`); continue; }
      accepted++;
      for (const id of Object.keys(o.value.nodes).filter(() => next() < 0.15).concat(slow.rootId)) assert.equal(hashScope(n.value, id), oracleHashScope(o.value, id), `step ${step}: tree hash of ${id}`);
      sameDocument(n.value, o.value, `step ${step}`);
      for (const id of Object.keys(slow.nodes)) if (!Object.hasOwn(o.value.nodes, id)) retired.push(id);
      fast = n.value; slow = o.value;
    }
    // Every node of the final tree, so a stale cache entry anywhere would show.
    for (const id of Object.keys(slow.nodes)) assert.equal(hashScope(fast, id), oracleHashScope(slow, id), `final tree hash of ${id}`);
    assert.equal(hashJson(fast as unknown as Json), hashJson(slow as unknown as Json));
    assert.ok(accepted > 60 && refused > 20, `the history exercised both paths (accepted ${accepted}, refused ${refused}; codes ${[...codes]})`);
  });
}
test('the random history reaches every refusal the engine can raise in reduce', () => {
  const seen = new Set<string>();
  for (const seed of [1, 2, 3, 4, 5, 6, 7, 8]) {
    const next = rng(seed); let slow = genesis(); const retired: string[] = [];
    for (let step = 0; step < 450; step++) {
      const command = randomCommand(next, slow, step, retired), o = attempt(() => oracleReduce(slow, structuredClone(command)));
      if (o.ok) { for (const id of Object.keys(slow.nodes)) if (!Object.hasOwn(o.value.nodes, id)) retired.push(id); slow = o.value; } else seen.add(o.error.code ?? o.error.name);
    }
  }
  for (const code of ['stale', 'branch', 'scope', 'missing-node', 'identity', 'ownership', 'cycle', 'missing-anchor', 'root', 'type', 'screens', 'ZodError']) assert.ok(seen.has(code), `no generated command was refused with ${code}; saw ${[...seen]}`);
});
test('a document the engine did not produce is fully validated, with the same errors as before, and a caller\'s copy is never shared', () => {
  const doc = genesis(); doc.nodes.page.children.push('a'); doc.nodes.a = { id: 'a', type: 'text', props: { text: 'x' }, children: [] };
  const command = { eventId: 'e', actorId: 'a', scopeId: 'page', branchId: 'main', baseRevision: doc.revision, transactionId: 't', operations: [{ op: 'text', nodeId: 'a', text: 'y' }] } as Command;
  const next = reduce(doc, command);
  assert.equal(doc.nodes.a.props.text, 'x', 'the input is untouched');
  doc.nodes.a.props.text = 'mutated by the caller'; doc.nodes.page.children.push('ghost');
  assert.equal(next.nodes.a.props.text, 'y', 'a later edit of the caller\'s object does not reach the result');
  assert.equal(next.nodes.page.children.length, 1);
  const bad = structuredClone(doc); bad.nodes.page.children = ['a', 'a'];
  const o = attempt(() => oracleValidate(bad)), n = attempt(() => validateDocument(bad));
  assert.deepEqual(n.ok ? 'ok' : n.error, o.ok ? 'ok' : o.error);
  assert.equal(n.ok, false);
  const orphan = structuredClone(doc); orphan.nodes.page.children = [];
  assert.deepEqual(attempt(() => validateDocument(orphan)).ok ? 'ok' : (attempt(() => validateDocument(orphan)) as { error: unknown }).error, (attempt(() => oracleValidate(orphan)) as { error: unknown }).error);
});
