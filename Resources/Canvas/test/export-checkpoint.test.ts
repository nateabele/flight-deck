import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashBytes } from '../src/host/storage.ts';
import { bundledResourceDefinitions, resourceDependencyHash } from '../src/kit/resources.ts';
import { PROFILE_IDS, RENDERER_VERSION } from '../src/kit/catalog.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { captureCheckpoint, loadCheckpoint } from '../src/engine/checkpoints.ts';
import { buildCheckpointExport } from '../src/engine/export.ts';
import { retained as retainedKit, compDocument, openPinned, openComp, declaration, rootProps, checkpoint, productionReader, phone, desktop } from './fixtures/comp.ts';
import type { Command, DocumentState } from '../src/engine/protocol.ts';

const production = fileURLToPath(new URL('../production/', import.meta.url));
const textOp = (state: DocumentState, nodeId: string, set: Record<string, string>, eventId: string): Command => ({ eventId, actorId: 'you', scopeId: 'root', branchId: state.branchId, baseRevision: state.revision, transactionId: eventId, operations: [{ op: 'setProps', nodeId, set, unset: [] }] });
async function declared() {
  const rig = await openPinned();
  await rig.engine.submit(rootProps(rig.engine.state, declaration()));
  await checkpoint(rig.engine, 'comp-r1');
  return rig;
}
const code = (expected: string) => (error: { code?: string }) => error.code === expected;

test('checkpoint.inspect and checkpoint.list return the captured screens, viewports and defaults', async () => {
  const { engine } = await declared();
  const listed = engine.checkpointSummaries()[0];
  assert.deepEqual(listed.screens, declaration().screens);
  assert.deepEqual(listed.viewports, [phone, desktop]);
  assert.equal(listed.defaultScreen, 'home'); assert.equal(listed.defaultViewport, 'phone');
  assert.equal('nodes' in listed, false, 'the list stays a summary');
  const inspected = await engine.inspectCheckpoint('comp-r1');
  assert.deepEqual(inspected.screens, listed.screens); assert.deepEqual(inspected.viewports, listed.viewports);
  assert.equal(inspected.defaultScreen, 'home'); assert.equal(inspected.defaultViewport, 'phone');
});

test('the declaration is frozen with the checkpoint: a later change does not rewrite what r1 captured', async () => {
  const { engine } = await declared();
  await engine.submit(rootProps(engine.state, { defaultScreen: 'settings', defaultViewport: 'desktop', viewports: [desktop] }));
  const first = (await engine.inspectCheckpoint('comp-r1'));
  assert.equal(first.defaultScreen, 'home'); assert.deepEqual(first.viewports, [phone, desktop]);
});

test('defaults resolve to the first declared screen and viewport; a checkpoint with no declaration reports none', async () => {
  const { engine } = await openPinned();
  await checkpoint(engine, 'plain');
  assert.deepEqual((await engine.inspectCheckpoint('plain')).screens, []);
  assert.equal(engine.checkpointSummaries()[0].defaultScreen, null);
  await engine.submit(rootProps(engine.state, { screens: [{ id: 'settings', label: 'Settings' }], viewports: [desktop] }));
  await checkpoint(engine, 'later');
  const later = engine.checkpointSummaries()[1];
  assert.equal(later.defaultScreen, 'settings'); assert.equal(later.defaultViewport, 'desktop');
});

test('export writes one page per screen x viewport, named <screen>@<viewport>.html, with the pages map and the entry', async () => {
  const { engine } = await declared();
  const out = await engine.exportCheckpoint('comp-r1');
  assert.deepEqual(out.html.map(p => p.path).sort(), ['home@desktop.html', 'home@phone.html', 'settings@desktop.html', 'settings@phone.html']);
  assert.deepEqual(out.pages, { 'home@phone': 'home@phone.html', 'home@desktop': 'home@desktop.html', 'settings@phone': 'settings@phone.html', 'settings@desktop': 'settings@desktop.html' });
  assert.equal(out.entry, 'home@phone.html');
  assert.equal(out.checkpointId, 'comp-r1');
  assert.equal(out.treeHash, engine.checkpoints[0].treeHash);
  const phoneHome = out.html.find(p => p.path === 'home@phone.html')!.html;
  assert.match(phoneHome, /width=390/); assert.match(phoneHome, /body\{width:390px;min-height:844px/);
  assert.match(phoneHome, /data-fd-screen="home"/);
  assert.match(phoneHome, />Welcome</); assert.match(phoneHome, />Continue</);
  assert.ok(!phoneHome.includes('Your name'), 'the settings screen is not on the home page');
  assert.match(out.html.find(p => p.path === 'settings@desktop.html')!.html, /placeholder="Your name"/);
});

test('pages have no script, no handler and no URL but the pinned kit stylesheet next to them', async () => {
  const { engine } = await declared();
  await engine.submit(textOp(engine.state, 'home-title', { text: '<script>alert(1)</script> "quoted" & done' }, 'xss'));
  await checkpoint(engine, 'comp-r2');
  const out = await engine.exportCheckpoint('comp-r2');
  for (const { html } of out.html) {
    assert.ok(!/<script/i.test(html) && !/\son[a-z]+\s*=/i.test(html) && !/javascript:/i.test(html), 'script-less');
    assert.deepEqual([...html.matchAll(/(?:href|src)="([^"]*)"/g)].map(m => m[1]), ['assets/kit.css']);
    assert.ok(!/https?:|\/\//.test(html.replace(/<!doctype[^>]*>/i, '')), 'no absolute or protocol-relative URL');
    assert.match(html, /script-src 'none'/); assert.match(html, /default-src 'none'/);
  }
  const home = out.html.find(p => p.path === 'home@phone.html')!.html;
  assert.match(home, /&lt;script&gt;alert\(1\)&lt;\/script&gt; "quoted" &amp; done/);
});

test('assets are the exact pinned kit bytes, never the current ones; licenses and versions are recorded', async () => {
  const host = new MemoryCanvasHost();
  const rig = await openPinned(host);
  await rig.engine.submit(rootProps(rig.engine.state, declaration()));
  await checkpoint(rig.engine, 'comp-r1');
  const out = await rig.engine.exportCheckpoint('comp-r1');
  assert.deepEqual(out.assets.map(a => a.path).sort(), ['assets/NOTICES.txt', 'assets/kit-catalog.json', 'assets/kit.css', 'assets/macOS-15-v2.json', 'assets/macOS-26-v2.json']);
  for (const asset of out.assets) {
    const bytes = await host.getBlob('canvas-a', asset.blobHash);
    assert.equal(hashBytes(bytes), asset.blobHash); assert.equal(bytes.length, asset.byteLength);
    assert.deepEqual(bytes, new Uint8Array(await readFile(production + asset.path.slice('assets/'.length))), 'pinned bytes equal the shipped kit this checkpoint pinned');
  }
  assert.ok(!out.assets.some(a => /preview\.js|shell\.js/.test(a.path)), 'engine and live renderer are not exported');
  const meta = JSON.parse(out.checkpointJson);
  assert.equal(meta.format, 'flightdeck-checkpoint-export'); assert.equal(meta.checkpointId, 'comp-r1');
  assert.deepEqual(meta.pages, out.pages); assert.equal(meta.entry, out.entry);
  assert.equal(meta.hashes.treeHash, out.treeHash);
  assert.equal(meta.versions.kit, 'apple-kit-1.4.0'); assert.equal(meta.versions.renderer, RENDERER_VERSION);
  assert.deepEqual(meta.versions.profiles, [...PROFILE_IDS].sort());
  assert.equal(meta.licenses[0].file, 'assets/NOTICES.txt');
  assert.equal(meta.hashes.files['assets/kit.css'], out.assets.find(a => a.path === 'assets/kit.css')!.blobHash);
  for (const page of out.html) assert.equal(meta.hashes.files[page.path], hashBytes(new TextEncoder().encode(page.html)));
  assert.deepEqual(Object.keys(meta.document.nodes).sort(), Object.keys(rig.engine.checkpoints[0].nodes).sort(), 'the frozen document is in the bundle');
  assert.ok(meta.manifest.resources.length === 7);
  assert.equal(new Set(out.html.map(p => p.path)).size, out.html.length);
});

test('the export is the frozen checkpoint, not the live document, and read-only: no head, branch or journal change', async () => {
  const { engine } = await declared();
  const frozen = await engine.exportCheckpoint('comp-r1');
  await engine.submit(textOp(engine.state, 'home-title', { text: 'Changed after r1' }, 'later-edit'));
  const head = engine.head, seq = engine.lastSeq, state = engine.state;
  const again = await engine.exportCheckpoint('comp-r1');
  assert.deepEqual(again, frozen, 'identical bytes before and after later edits');
  assert.ok(!again.html[0].html.includes('Changed after r1'));
  assert.deepEqual(engine.head, head); assert.equal(engine.lastSeq, seq); assert.deepEqual(engine.state, state);
});

test('an unknown checkpoint is checkpoint_missing', async () => {
  const { engine } = await declared();
  await assert.rejects(engine.exportCheckpoint('nope'), code('checkpoint_missing'));
});

test('a checkpoint that pinned no kit is version_missing, not drawn with the current kit', async () => {
  const { engine } = await openComp();
  await engine.submit(rootProps(engine.state, declaration()));
  await checkpoint(engine, 'bare');
  await assert.rejects(engine.exportCheckpoint('bare'), code('version_missing'));
});

test('a missing pinned blob is version_missing and nothing is substituted', async () => {
  const host = new MemoryCanvasHost();
  const { engine } = await openPinned(host);
  await engine.submit(rootProps(engine.state, declaration()));
  await checkpoint(engine, 'comp-r1');
  const css = (await engine.exportCheckpoint('comp-r1')).assets.find(a => a.path === 'assets/kit.css')!;
  host.blobs.delete(css.blobHash);
  await assert.rejects(engine.exportCheckpoint('comp-r1'), code('version_missing'));
});

test('a checkpoint pinned to an older kit than this build draws is version_missing', async () => {
  const files = new Map(bundledResourceDefinitions.map(d => [d.file, new TextEncoder().encode('older-kit:' + d.file)]));
  const kitVersion = 'apple-kit-1.2.0';
  const resources = bundledResourceDefinitions.map(d => {
    const bytes = files.get(d.file)!, metadata = { resourceId: d.resourceId, version: d.kind === 'kit' || d.resourceId === 'builtin.kit.catalog' || d.resourceId === 'builtin.notices' ? kitVersion : d.resourceId === 'builtin.renderer' ? 'canvas-renderer-2.5.1' : d.version, kind: d.kind, dependencies: [] };
    const pin = { file: d.file, blobHash: hashBytes(bytes), byteLength: bytes.length, resource: metadata };
    return { ...pin, resource: { ...metadata, hash: resourceDependencyHash(pin) } };
  });
  const manifest = { schemaVersion: 1, kitVersion, rendererVersion: 'canvas-renderer-2.5.1', profiles: Object.fromEntries(PROFILE_IDS.map(p => [p, 'builtin.profile.' + p])), resources };
  // An engine of this build cannot make such a checkpoint, so build the retained record the way an older build stored it.
  const state = compDocument(); Object.assign(state.nodes.root.props, declaration());
  const prepared = captureCheckpoint(state, 'root', { id: 'old', label: 'old', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: manifest as never, nodeReferences: [] } });
  const blobs = new Map([...prepared.blobs.map(b => [b.hash, b.bytes] as const), ...resources.map(r => [r.blobHash, files.get(r.file)!] as const)]);
  const retained = await loadCheckpoint(prepared.checkpoint, async hash => blobs.get(hash)!);
  await assert.rejects(buildCheckpointExport(retained, async hash => blobs.get(hash)!, 'canvas-a'), (error: { code?: string; message?: string }) => error.code === 'version_missing' && /apple-kit-1\.2\.0/.test(error.message ?? ''));
});

test('a document with no declaration exports one implicit page, root@default, and says so', async () => {
  const { engine } = await openPinned();
  await checkpoint(engine, 'plain');
  const out = await engine.exportCheckpoint('plain');
  assert.deepEqual(out.pages, { 'root@default': 'root@default.html' }); assert.equal(out.entry, 'root@default.html');
  assert.equal(JSON.parse(out.checkpointJson).implicit, true);
});

test('a page set past the bound is refused instead of truncated', async () => {
  const rig = await openPinned();
  const screens = Array.from({ length: 32 }, (_, i) => `s${i}`), viewports = Array.from({ length: 9 }, (_, i) => ({ id: `v${i}`, profile: 'p', width: 300, height: 300 }));
  const { engine } = rig;
  for (const id of screens) await engine.submit({ eventId: `n-${id}`, actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: engine.state.revision, transactionId: `n-${id}`, operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id, type: 'VStack', props: {}, children: [] } }] });
  await engine.submit(rootProps(engine.state, { screens: screens.map(id => ({ id, label: id })), viewports }));
  await checkpoint(engine, 'big');
  await assert.rejects(engine.exportCheckpoint('big'), code('export_too_large'));
});

test('exporting through an engine that is not the owner of the bytes is refused when the lease is gone', async () => {
  const host = new MemoryCanvasHost();
  const { engine } = await openPinned(host);
  await checkpoint(engine, 'plain');
  host.enabled = false;
  await assert.rejects(engine.exportCheckpoint('plain'), code('version_missing'));
  void CanvasEngine; void productionReader;
});

// ---- fix round: historical implementations, identity and names ----
test('F4: a same-kit checkpoint pinned to another renderer is version_missing, never drawn with the current renderer', async () => {
  const { hydrated, read } = await retainedKit({ renderer: 'canvas-renderer-2.5.1' });
  await assert.rejects(buildCheckpointExport(hydrated, read, 'canvas-a'), (error: { code?: string; message?: string }) => error.code === 'version_missing' && /canvas-renderer-2\.5\.1/.test(error.message ?? ''));
});
test('F4: a pinned profile whose bytes are not the metrics this build draws with is version_missing', async () => {
  const { hydrated, read } = await retainedKit({ tamperProfile: true });
  await assert.rejects(buildCheckpointExport(hydrated, read, 'canvas-a'), (error: { code?: string; message?: string }) => error.code === 'version_missing' && /macOS-15-v2/.test(error.message ?? ''));
});
test('F4: the exact pinned implementation of this build still exports', async () => {
  const { hydrated, read } = await retainedKit();
  const out = await buildCheckpointExport(hydrated, read, 'canvas-a');
  assert.equal(out.checkpointId, 'pinned');
});
test('F3: checkpoint.json carries the canvas, document and tree identity a replacement is checked against', async () => {
  const { engine } = await declared();
  const meta = JSON.parse((await engine.exportCheckpoint('comp-r1')).checkpointJson);
  assert.equal(meta.canvasId, 'canvas-a'); assert.equal(meta.documentId, 'comp-doc'); assert.equal(meta.hashes.treeHash, engine.checkpoints[0].treeHash);
});
test('F7: ids that differ only by case would write one file on a case-insensitive disk, so the declaration is refused', async () => {
  const { engine } = await openPinned();
  await engine.submit({ eventId: 'dup', actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'dup', operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id: 'Home', type: 'VStack', props: {}, children: [] } }] });
  await assert.rejects(engine.submit(rootProps(engine.state, declaration({ screens: [{ id: 'home', label: 'a' }, { id: 'Home', label: 'b' }] }))), code('screens'));
  await assert.rejects(engine.submit(rootProps(engine.state, declaration({ viewports: [phone, { ...desktop, id: 'PHONE' }] }))), code('screens'));
});
test('F7: screens a and a-b with viewports c and b-c would both write snapshot@a-b-c.png, so the declaration is refused', async () => {
  const { engine } = await openPinned();
  for (const id of ['a', 'a-b']) await engine.submit({ eventId: `n-${id}`, actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: engine.state.revision, transactionId: `n-${id}`, operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id, type: 'VStack', props: {}, children: [] } }] });
  await assert.rejects(engine.submit(rootProps(engine.state, { screens: [{ id: 'a', label: 'a' }, { id: 'a-b', label: 'ab' }], viewports: [{ ...phone, id: 'c' }, { ...phone, id: 'b-c' }] })), (error: { code?: string; message?: string }) => error.code === 'screens' && /snapshot|collide/i.test(error.message ?? ''));
});
test('F7: maximum-length ids are accepted and every page name is exported unchanged', async () => {
  const { engine } = await openPinned();
  const screen = 's'.repeat(64), viewport = 'v'.repeat(64);
  await engine.submit({ eventId: 'long', actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'long', operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id: screen, type: 'VStack', props: {}, children: [] } }] });
  await engine.submit(rootProps(engine.state, { screens: [{ id: screen, label: 'long' }], viewports: [{ ...phone, id: viewport }] }));
  await checkpoint(engine, 'long-r1');
  const out = await engine.exportCheckpoint('long-r1');
  assert.deepEqual(out.html.map(p => p.path), [`${screen}@${viewport}.html`]);
  assert.equal(out.html[0].path.length, 134);
});
