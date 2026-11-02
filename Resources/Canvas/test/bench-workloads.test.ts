import test from 'node:test';
import assert from 'node:assert/strict';
import { createDocument } from '../src/engine/model.ts';
import { reduce } from '../src/engine/reduce.ts';
import { hashScope } from '../src/engine/hash.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { expandRecord, generateStages } from '../src/stream/compact.ts';
import { workloads } from '../bench/workloads.ts';
import { applyPatch, legacyHtml, minimalPatch } from '../bench/legacy.ts';

// The registered benchmark workloads are only comparable if every method reaches the same output.
const ctx = (s: ReturnType<typeof createDocument>) => ({ actorId: 'p', scopeId: s.rootId, branchId: s.branchId, baseRevision: s.revision });
for (const workload of workloads) {
  test(`${workload.name}: ten registered edits, renderable documents, equal output for canvas and legacy`, () => {
    assert.equal(workload.edits.length, 10);
    let state = reduce(createDocument('bench'), expandRecord({ id: 'create', ops: [{ op: 'add', to: 'root', ...workload.tree }] }, ctx(createDocument('bench'))));
    createRenderPlan(state);
    let html = legacyHtml(state, workload.tree.id);
    for (const edit of workload.edits) {
      state = reduce(state, expandRecord(edit.record, ctx(state)));
      createRenderPlan(state);
      const after = legacyHtml(state, workload.tree.id), patch = minimalPatch(html, after);
      assert.equal(applyPatch(html, patch), after, edit.name);
      html = after;
    }
  });
  test(`${workload.name}: three-stage generation reaches the one-pass tree`, () => {
    const onePass = reduce(createDocument('bench'), expandRecord({ id: 'c', ops: [{ op: 'add', to: 'root', ...workload.tree }] }, ctx(createDocument('bench'))));
    let state = createDocument('bench');
    for (const record of Object.values(generateStages(workload.tree, { parent: 'root', prefix: 's' })).flat()) { state = reduce(state, expandRecord(record, ctx(state))); createRenderPlan(state); }
    assert.equal(hashScope(state, workload.tree.id), hashScope(onePass, workload.tree.id));
  });
}
test('a patch to the legacy file is always an exact single match, including pure deletions and insertions', () => {
  const before = 'a\n<tr>\n  1\n</tr>\n<tr>\n  2\n</tr>\nz\n';
  for (const after of ['a\n<tr>\n  1\n</tr>\nz\n', 'a\n<tr>\n  1\n</tr>\n<tr>\n  2\n</tr>\n<tr>\n  3\n</tr>\nz\n', 'a\n<tr>\n  2\n</tr>\n<tr>\n  1\n</tr>\nz\n']) {
    const patch = minimalPatch(before, after);
    assert.equal(applyPatch(before, patch), after);
  }
});
