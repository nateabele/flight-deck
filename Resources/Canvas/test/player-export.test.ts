import test from 'node:test';
import assert from 'node:assert/strict';
import { hashBytes } from '../src/host/storage.ts';
import { PLAYER_FORMAT, playerDocument } from '../src/player/document.ts';
import { resolveLocation } from '../src/player/location.ts';
import { openPinned, declaration, rootProps, checkpoint, phone, desktop, compDocument } from './fixtures/comp.ts';
import { playerBundle, playerOptions } from './fixtures/player.ts';
import type { Command, DocumentState, Json } from '../src/engine/protocol.ts';

// `export-checkpoint --player` adds exactly player.html, player.js and document.json to the static export; without it nothing changes.
async function declared(navigate: Json | undefined = 'settings') {
  const rig = await openPinned();
  await rig.engine.submit(rootProps(rig.engine.state, declaration()));
  if (navigate !== undefined) await rig.engine.submit({ eventId: 'nav', actorId: 'producer', scopeId: 'root', branchId: 'main', baseRevision: rig.engine.state.revision, transactionId: 'nav', operations: [{ op: 'setProps', nodeId: 'home-go', set: { navigate }, unset: [] }] } as Command);
  await checkpoint(rig.engine, 'comp-r1');
  return rig;
}
const decode = (html: string) => JSON.parse(html);

test('without the player option the export is byte-for-byte what it was: no player file, no player field', async () => {
  const { engine } = await declared();
  const out = await engine.exportCheckpoint('comp-r1');
  assert.deepEqual(out.html.map(p => p.path).sort(), ['home@desktop.html', 'home@phone.html', 'settings@desktop.html', 'settings@phone.html']);
  assert.equal('player' in out, false); assert.equal('player' in JSON.parse(out.checkpointJson), false);
});

test('with the player option the plan adds exactly index.html, player.html, player.js and document.json, and the static pages are all still there', async () => {
  const { engine } = await declared();
  const plain = await engine.exportCheckpoint('comp-r1'), out = await engine.exportCheckpoint('comp-r1', await playerOptions());
  assert.deepEqual(out.html.map(p => p.path).sort(), [...plain.html.map(p => p.path), 'document.json', 'index.html', 'player.html', 'player.js'].sort());
  for (const page of plain.html) assert.equal(out.html.find(p => p.path === page.path)!.html, page.html, `${page.path} is unchanged`);
  assert.deepEqual(out.assets, plain.assets, 'the kit stylesheet and assets are the same pinned ones');
  // The phone viewer opens `index.html` before any other page, so a player export's entry is the player under that name: the same bytes as player.html.
  assert.equal(out.entry, 'index.html'); assert.equal(plain.entry, 'home@phone.html'); assert.equal(out.player, 'player.html');
  assert.equal(out.html.find(p => p.path === 'index.html')!.html, out.html.find(p => p.path === 'player.html')!.html, 'index.html is player.html byte for byte');
  assert.equal(JSON.parse(out.checkpointJson).entry, 'home@phone.html', 'checkpoint.json still names the static default page');
  assert.equal(out.html.find(p => p.path === 'player.js')!.html, (await playerBundle()).js);
  const meta = JSON.parse(out.checkpointJson);
  for (const name of ['index.html', 'player.html', 'player.js', 'document.json']) assert.equal(meta.hashes.files[name], hashBytes(new TextEncoder().encode(out.html.find(p => p.path === name)!.html)), `${name} is covered by the manifest hash map`);
  assert.deepEqual(meta.player, { entry: 'player.html', index: 'index.html', script: 'player.js', document: 'document.json', format: PLAYER_FORMAT });
});

test('document.json has exactly the published shape', async () => {
  const { engine } = await declared();
  const out = await engine.exportCheckpoint('comp-r1', await playerOptions());
  const doc = decode(out.html.find(p => p.path === 'document.json')!.html);
  assert.deepEqual(Object.keys(doc).sort(), ['checkpointId', 'document', 'engineVersion', 'entryScreen', 'flows', 'format', 'interaction', 'rendererVersion', 'screens', 'stylesheet', 'treeHash', 'viewports']);
  assert.equal(doc.format, 'fd-canvas-player-1'); assert.equal(doc.checkpointId, 'comp-r1'); assert.equal(doc.treeHash, out.treeHash);
  const meta = JSON.parse(out.checkpointJson);
  assert.equal(doc.engineVersion, meta.versions.engine); assert.equal(doc.rendererVersion, meta.versions.renderer);
  assert.equal(doc.entryScreen, 'home');
  assert.deepEqual(doc.screens, [{ id: 'home', title: 'Home' }, { id: 'settings', title: 'Settings' }]);
  assert.deepEqual(doc.viewports, [{ id: 'phone', width: 390, height: 844 }, { id: 'desktop', width: 1000, height: 700 }], 'the default viewport is first');
  assert.deepEqual(doc.flows, [{ from: 'home-go', to: 'settings' }]);
  assert.deepEqual(Object.keys(doc.document).sort(), ['branchId', 'documentId', 'nodes', 'revision', 'rootId', 'tombstones']);
  assert.deepEqual(doc.document.nodes, meta.document.nodes); assert.equal(doc.document.rootId, 'root');
  assert.equal(doc.interaction, null); assert.equal(doc.stylesheet, 'assets/kit.css');
});

test('the default viewport leads even when it is declared second; flows are empty without navigate', async () => {
  const rig = await openPinned();
  await rig.engine.submit(rootProps(rig.engine.state, declaration({ defaultViewport: 'desktop' })));
  await checkpoint(rig.engine, 'r');
  const doc = decode((await rig.engine.exportCheckpoint('r', await playerOptions())).html.find(p => p.path === 'document.json')!.html);
  assert.deepEqual(doc.viewports.map((v: { id: string }) => v.id), ['desktop', 'phone']); assert.deepEqual(doc.flows, []);
});

test('a document with no declared screens has one screen, the document, and one default viewport', async () => {
  const rig = await openPinned(); await checkpoint(rig.engine, 'plain');
  const doc = decode((await rig.engine.exportCheckpoint('plain', await playerOptions())).html.find(p => p.path === 'document.json')!.html);
  assert.equal(doc.entryScreen, 'root'); assert.deepEqual(doc.screens, [{ id: 'root', title: 'Document' }]);
  assert.deepEqual(doc.viewports, [{ id: 'default', width: 1000, height: 720 }]);
});

test('player.html embeds the same data, loads only player.js and the kit stylesheet, and its policy allows no network', async () => {
  const { engine } = await declared();
  const out = await engine.exportCheckpoint('comp-r1', await playerOptions());
  const html = out.html.find(p => p.path === 'player.html')!.html, json = out.html.find(p => p.path === 'document.json')!.html;
  const data = /<script type="application\/json" id="fd-player-data">([\s\S]*?)<\/script>/.exec(html)![1];
  assert.deepEqual(JSON.parse(data), JSON.parse(json), 'the embedded data is document.json');
  assert.ok(!data.includes('<'), 'nothing in the data can close the script element');
  assert.deepEqual([...html.matchAll(/(?:href|src)="([^"]*)"/g)].map(m => m[1]), ['assets/kit.css', 'player.js']);
  assert.match(html, /script-src 'self'/); assert.match(html, /connect-src 'none'/); assert.match(html, /default-src 'none'/); assert.match(html, /frame-src about:/);
  assert.ok(!/\son[a-z]+\s*=/i.test(html) && !/javascript:/i.test(html));
});

test('hostile text in the document cannot break out of the embedded data', async () => {
  const rig = await openPinned();
  await rig.engine.submit(rootProps(rig.engine.state, declaration()));
  await rig.engine.submit({ eventId: 'x', actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: rig.engine.state.revision, transactionId: 'x', operations: [{ op: 'setProps', nodeId: 'home-title', set: { text: '</script><script>alert(1)</script><!--  ' }, unset: [] }] } as Command);
  await checkpoint(rig.engine, 'x');
  const html = (await rig.engine.exportCheckpoint('x', await playerOptions())).html.find(p => p.path === 'player.html')!.html;
  assert.equal(html.match(/<script/g)!.length, 2, 'the data block and player.js only');
  assert.match(JSON.parse(/id="fd-player-data">([\s\S]*?)<\/script>/.exec(html)![1]).document.nodes['home-title'].props.text, /^<\/script><script>alert\(1\)<\/script><!--/);
});

test('more than 64 files is refused, and so is more than 10 MB', async () => {
  const rig = await openPinned();
  const screens = Array.from({ length: 8 }, (_, i) => ({ id: `s${i}`, label: `S${i}` })), viewports = Array.from({ length: 8 }, (_, i) => ({ ...phone, id: `v${i}` }));
  await rig.engine.submit({ eventId: 'wide', actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: rig.engine.state.revision, transactionId: 'wide', operations: [
    ...screens.map(s => ({ op: 'insert' as const, parentId: 'root', beforeId: null, node: { id: s.id, type: 'VStack', props: {}, children: [] } })),
    { op: 'setProps', nodeId: 'root', set: { screens, viewports }, unset: [] }] });
  await checkpoint(rig.engine, 'wide');
  assert.ok((await rig.engine.exportCheckpoint('wide')).html.length === 64, 'the static export alone is allowed');
  await assert.rejects(rig.engine.exportCheckpoint('wide', await playerOptions()), (e: { code?: string }) => e.code === 'export_too_large');
  const big = await openPinned();
  await big.engine.submit(rootProps(big.engine.state, declaration()));
  await checkpoint(big.engine, 'big');
  await assert.rejects(big.engine.exportCheckpoint('big', { player: { js: 'x'.repeat(10 * 1024 * 1024) } }), (e: { code?: string }) => e.code === 'export_too_large');
});

test('document.json carries the captured interaction snapshot unchanged', () => {
  const state: DocumentState = compDocument();
  const interaction = { schemaVersion: 1 as const, revision: state.revision, controls: [{ nodeId: 'settings-name', identity: 'i', serializerVersion: 1 as const, value: 'Grace' }] };
  const doc = playerDocument({ checkpointId: 'c', treeHash: 'h', engineVersion: 'e', rendererVersion: 'r', state, viewports: [phone], defaultViewport: 'phone', interaction, stylesheet: 'assets/kit.css' });
  assert.deepEqual(doc.interaction, interaction);
});

test('?size and #screen resolve against the document, and anything unknown falls back to the entry screen and the first viewport', () => {
  const doc = { entryScreen: 'home', screens: [{ id: 'home', title: 'Home' }, { id: 'settings', title: 'Settings' }], viewports: [{ id: 'phone', width: 390, height: 844 }, { id: 'desktop', width: 1000, height: 700 }] };
  assert.deepEqual(resolveLocation(doc, '', ''), { screen: 'home', viewport: 'phone' });
  assert.deepEqual(resolveLocation(doc, '#settings', '?size=desktop'), { screen: 'settings', viewport: 'desktop' });
  assert.deepEqual(resolveLocation(doc, '#nope', '?size=huge'), { screen: 'home', viewport: 'phone' });
  assert.deepEqual(resolveLocation(doc, '#%E0%A4%A', ''), { screen: 'home', viewport: 'phone' });
});
void desktop;

test('player.js is a read-only draw: no engine, journal, history, annotation, stream or project code goes into it, and no eval or I/O call', async () => {
  const { js, inputs } = await playerBundle();
  const forbidden = inputs.filter(i => /src\/(engine\/(commit|recovery|reduce|restore|branches|events|export|feedback|annotations)|history|annotations|stream|project\/(?!html)|shell)/.test(i.path));
  assert.deepEqual(forbidden, [], 'no engine, journal or live-canvas module');
  assert.ok(inputs.filter(i => i.path.startsWith('src/host/')).every(i => i.bytes < 500), 'no host storage code survives');
  for (const text of ['eval(', 'new Function(', 'postMessage', 'localStorage', 'sessionStorage', 'indexedDB', 'fetch(', 'XMLHttpRequest', 'WebSocket', 'Worker', 'sendBeacon', 'import(', 'setTimeout("', "setInterval('"]) assert.ok(!js.includes(text), text);
  assert.match(js, /jitless/, 'zod runs on its interpreter, never a generated function');
  assert.ok(js.length < 1024 * 1024, 'well inside the size budget');
});
