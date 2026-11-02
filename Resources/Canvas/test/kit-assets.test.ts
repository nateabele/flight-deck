import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
const root = new URL('../', import.meta.url);
const hash = (bytes: Uint8Array) => createHash('sha256').update(bytes).digest('hex');
test('production files match the native allowlist manifest and CSS stays in the preview', async () => {
  const manifest = JSON.parse(await readFile(new URL('production/manifest.json', root), 'utf8'));
  assert.equal(Object.keys(manifest.files).length, 11);
  for (const [file, digest] of Object.entries(manifest.files)) assert.equal(hash(await readFile(new URL(`production/${file}`, root))), digest, file);
  const shell = await readFile(new URL('production/index.html', root), 'utf8');
  const preview = await readFile(new URL('production/preview.html', root), 'utf8');
  assert.ok(!shell.includes('kit.css')); assert.ok(preview.includes('kit.css')); assert.ok(!preview.includes('canvas.css'));
  const notices = await readFile(new URL('production/NOTICES.txt', root), 'utf8');
  for (const name of ['Puppertino', 'Edgar Pérez', 'zod', '@noble/hashes']) assert.ok(notices.includes(name), name);
});
test('every implementation version matches its immutable release ledger', async () => {
  const lock = JSON.parse(await readFile(new URL('kit-lock.json', root), 'utf8'));
  const releases = JSON.parse(await readFile(new URL('kit-releases.json', root), 'utf8'));
  for (const pin of lock.resources) assert.deepEqual(releases.resources[`${pin.resource.resourceId}@${pin.resource.version}`], { blobHash: pin.blobHash, dependencyHash: pin.resource.hash });
});
test('Task5 appends versions without changing any frozen 1.0 or 1.1 resource entry', async () => {
  const frozen = JSON.parse(await readFile(new URL('test/fixtures/kit-releases-pre-task5.json', root), 'utf8'));
  const releases = JSON.parse(await readFile(new URL('kit-releases.json', root), 'utf8'));
  assert.ok(Object.keys(frozen.resources).some(key => key.includes('1.0.0')));
  assert.ok(Object.keys(frozen.resources).some(key => key.includes('1.1.0')));
  for (const [key, entry] of Object.entries(frozen.resources)) assert.deepEqual(releases.resources[key], entry, key);
});
test('review fixes retain every pre-review implementation byte pin', async () => {
  const frozen = JSON.parse(await readFile(new URL('test/fixtures/kit-releases-pre-r1.json', root), 'utf8'));
  const releases = JSON.parse(await readFile(new URL('kit-releases.json', root), 'utf8'));
  assert.equal(Object.keys(frozen.resources).length, 21);
  for (const [key, entry] of Object.entries(frozen.resources)) assert.deepEqual(releases.resources[key], entry, key);
});
test('Puppertino sources and license match the pinned import provenance', async () => {
  const provenance = JSON.parse(await readFile(new URL('third-party/Puppertino/provenance.json', root), 'utf8'));
  assert.equal(provenance.revision, '71faf544f9815355d525c77d4af7f1ae32d5ce3c');
  for (const [file, expected] of Object.entries(provenance.files) as [string, { sha256: string, bytes: number; }][]) {
    const bytes = await readFile(new URL(`third-party/Puppertino/${file}`, root)); assert.equal(hash(bytes), expected.sha256); assert.equal(bytes.length, expected.bytes);
  }
});

import { createDocument } from '../src/engine/model.ts';
import { reduce } from '../src/engine/reduce.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
test('canonical skill kit example uses the real command and render APIs', async () => {
  const skill = await readFile(new URL('../../CanvasSkill/references/kit.md', import.meta.url), 'utf8');
  const match = skill.match(/flightdeck canvas apply CANVAS_ID '(.*)'/);
  assert.ok(match);
  const state = createDocument('skill-example'), command = JSON.parse(match[1]); command.baseRevision = state.revision;
  const candidate = reduce(state, command); const plan = createRenderPlan(candidate);
  assert.equal(plan.nodes.get('save')?.type, 'Button'); assert.equal(plan.nodes.get('name')?.props.field?.placeholder, 'Name');
});
