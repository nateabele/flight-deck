import { test } from 'node:test';
import assert from 'node:assert/strict';
import { catalog, aliases, validateKitNode, KIT_VERSION } from '../src/kit/catalog.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { createDocument } from '../src/engine/model.ts';

test('every kit recipe, supported style and AppKit alias has a strict working render plan', () => {
  for (const type of [...Object.keys(catalog), ...Object.keys(aliases)]) {
    const canonical = aliases[type] ?? type;
    for (const style of [undefined, ...(catalog[canonical].styles ?? [])]) {
      const state = createDocument('kit');
      state.nodes.control = { id: 'control', type, props: type === 'text' ? { text: '' } : style ? { style } : {}, children: [] };
      let child = 'control', recipe = catalog[canonical];
      while (recipe.parent) {
        const parentType = recipe.parent[0], id = `parent-${child}`;
        state.nodes[id] = { id, type: parentType, props: {}, children: [child] }; child = id; recipe = catalog[parentType];
      }
      state.nodes.root.children = [child];
      assert.ok(createRenderPlan(state).nodes.get('control'), `${type}/${style}`);
    }
  }
  assert.equal(KIT_VERSION, 'apple-kit-1.0.0');
});

test('all recipes reject unsupported styles, props and executable/URL attributes', () => {
  for (const type of [...Object.keys(catalog), ...Object.keys(aliases)]) {
    for (const props of [{ style: 'invented' }, { onClick: 'alert(1)' }, { className: 'pup-btn' }, { src: 'https://example.com' }, { title: {} }]) {
      assert.throws(() => validateKitNode({ id: 'bad', type, props, children: [] } as any), /unsupported_|invalid_prop/);
    }
  }
  for (const props of [{ controlSize: 'huge' }, { appearance: 'sepia' }, { osProfile: 'latest' }, { width: '100%' }, { enabled: 'yes' }, { accent: 'url(x)' }]) {
    assert.throws(() => validateKitNode({ id: 'bad', type: 'Button', props, children: [] } as any));
  }
});

test('unsupported props in the final node refuse a complete plan', () => {
  const state = createDocument('kit');
  state.nodes.root.children = ['first', 'last'];
  state.nodes.first = { id: 'first', type: 'Button', props: { title: 'Save', role: 'default' }, children: [] };
  state.nodes.last = { id: 'last', type: 'NSButton', props: { style: 'mystery' }, children: [] };
  assert.throws(() => createRenderPlan(state), /unsupported_style.*last/);
});

import { readFile } from 'node:fs/promises';
import { captureKitResources, componentResource, kitDependencyReferences, createBundledKitReader } from '../src/kit/resources.ts';
import { hashBytes } from '../src/host/storage.ts';
test('checkpoint hook supplies exact bytes, distinct semantic hashes, immutable versions and corruption refusal', async () => {
  const root = new URL('../production/', import.meta.url);
  const manifest = JSON.parse(await readFile(new URL('kit-manifest.json', root), 'utf8'));
  const capture = await captureKitResources(manifest, async file => new Uint8Array(await readFile(new URL(file, root))));
  assert.equal(capture.blobs.length, 7);
  for (const { pin, bytes } of capture.blobs) { assert.equal(hashBytes(bytes), pin.blobHash); assert.notEqual(pin.resource.hash, pin.blobHash); }
  await assert.rejects(captureKitResources({ ...manifest, kitVersion: 'future' }, async () => new Uint8Array()), /missing_kit_version/);
  await assert.rejects(captureKitResources(manifest, async () => new Uint8Array()), /missing_kit_bytes/);
});

test('semantic component/alias references depend on a pinned catalog and explicit OS profile', async () => {
  const manifest = JSON.parse(await readFile(new URL('../production/kit-manifest.json', import.meta.url), 'utf8'));
  assert.deepEqual(componentResource(manifest, 'NSButton'), componentResource(manifest, 'Button'));
  assert.equal(componentResource(manifest, 'Button').dependencies[0].resourceId, 'builtin.kit.catalog');
  const refs = kitDependencyReferences(manifest, 'macOS-15-v1');
  assert.equal(refs.length, 6); assert.ok(refs.some(r => r.resourceId === 'builtin.profile.macOS-15-v1'));
  assert.ok(!refs.some(r => r.resourceId === 'builtin.profile.macOS-26-v1'));
  assert.throws(() => kitDependencyReferences(manifest, 'latest'), /missing_kit_profile/);
  const calls: any[] = [];
  const reader = createBundledKitReader('canvas', { instanceId: 'a', generation: '1' }, async request => { calls.push(request); return { encoding: 'base64', data: 'a2l0' }; });
  assert.equal(new TextDecoder().decode(await reader('kit.css')), 'kit');
  assert.equal(calls[0].method, 'bundledResource');
  await assert.rejects(reader('../secret'), /unsupported_kit_resource/);
});

test('button chrome uses measured padding for every title without a fixture-only width', () => {
  for (const title of ['Save', 'Cancel', 'Apply changes', '']) {
    const state = createDocument('button-labels'); state.nodes.root.children = ['button']; state.nodes.button = { id: 'button', type: 'Button', props: { title }, children: [] };
    const props = createRenderPlan(state).nodes.get('button')!.props;
    assert.equal(props.styles['--kit-reference-width'], undefined);
    assert.ok(Number.parseFloat(props.styles['--kit-button-padding']) > 0);
  }
});

import { validateKitManifest, resourceDependencyHash } from '../src/kit/resources.ts';
test('manifest rejects substituted implementation versions and mismatched resource roles', async () => {
  const original = JSON.parse(await readFile(new URL('../production/kit-manifest.json', import.meta.url), 'utf8'));
  for (const change of [{ version: 'unshipped' }, { resourceId: 'other.renderer' }, { kind: 'font' }]) {
    const m = structuredClone(original), pin = m.resources[0]; Object.assign(pin.resource, change);
    const { hash, ...metadata } = pin.resource; pin.resource.hash = resourceDependencyHash({ ...pin, resource: metadata });
    assert.throws(() => validateKitManifest(m), /invalid_kit_manifest|missing_kit_version/);
  }
});

test('controlSize applies system-font sizes to radio, editor and container recipes',()=>{
  for(const type of ['RadioGroup','TextEditor','Toolbar']) {
    const state=createDocument('sizes');state.nodes.root.children=['sample'];state.nodes.sample={id:'sample',type,props:{controlSize:'mini'},children:[]};
    assert.equal(createRenderPlan(state).nodes.get('sample')!.props.styles['--kit-font-size'],'9px');
  }
});
