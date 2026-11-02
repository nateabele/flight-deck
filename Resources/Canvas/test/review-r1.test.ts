import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createDocument } from '../src/engine/model.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { compatibleValue, normalizedValue } from '../src/kit/constraints.ts';
import { catalog } from '../src/kit/catalog.ts';
import { validateKitManifest, kitDependencyReferences } from '../src/kit/resources.ts';

test('R1 finite progress bounds cannot produce nonfinite derived DOM numbers', () => {
  const state = createDocument('progress'); state.nodes.root.children = ['p']; state.nodes.p = { id: 'p', type: 'ProgressView', props: { min: -1e308, max: 1e308, value: 0 }, children: [] };
  assert.throws(() => createRenderPlan(state), /invalid_prop.*range/);
  state.nodes.p.props = { min: 10, max: 20, value: 15 };
  assert.deepEqual(createRenderPlan(state).nodes.get('p')!.props.progress, { max: 10, value: 5 });
});
test('R3 changed constraints have an explicit legal fallback and retain compatible values', () => {
  const range = { kind: 'number' as const, min: 0, max: 2, step: 0.5 };
  assert.equal(compatibleValue('9', range), false); assert.equal(compatibleValue('1.25', range), false); assert.equal(compatibleValue('1.5', range), true);
  assert.equal(normalizedValue('9', range), '2'); assert.equal(normalizedValue('1.25', range), '1.5');
  assert.equal(normalizedValue('private', { kind: 'text', maxLength: 3 }), 'pri'); assert.equal(compatibleValue('abc', { kind: 'text', maxLength: 3 }), true);
});
test('R3 maxLength is a supported integer constraint rather than an HTML parse accident', () => {
  const state = createDocument('text'); state.nodes.root.children = ['field']; state.nodes.field = { id: 'field', type: 'TextField', props: { maxLength: 1.5 }, children: [] };
  assert.throws(() => createRenderPlan(state), /invalid_prop.*maxLength/);
});
test('R5 required SwiftUI vocabulary is explicit, including bounded NavigationSplitView', () => {
  for (const type of ['Button', 'Toggle', 'Picker', 'Form', 'NavigationSplitView']) assert.ok(Object.hasOwn(catalog, type), type);
  const state = createDocument('split'); state.nodes.root.type = 'NavigationSplitView'; state.nodes.root.props = { columnVisibility: 'invented' };
  assert.throws(() => createRenderPlan(state), /invalid_prop/);
});
test('released 1.0 resource hashes remain unchanged in the appended release ledger', async () => {
  const previous = JSON.parse(await readFile(new URL('./fixtures/kit-releases-1.0.0.json', import.meta.url), 'utf8'));
  const current = JSON.parse(await readFile(new URL('../kit-releases.json', import.meta.url), 'utf8'));
  for (const [version, pin] of Object.entries(previous.resources)) assert.deepEqual(current.resources[version], pin, version);
});
test('old kit/profile references are explicit missing-version errors, never silent CSS upgrades', async () => {
  const previous = JSON.parse(await readFile(new URL('./fixtures/kit-manifest-1.0.0.json', import.meta.url), 'utf8'));
  assert.throws(() => validateKitManifest(previous), /missing_kit_version/);
  const current = JSON.parse(await readFile(new URL('../production/kit-manifest.json', import.meta.url), 'utf8'));
  assert.throws(() => kitDependencyReferences(current, 'macOS-15-v1'), /missing_kit_profile/);
});
