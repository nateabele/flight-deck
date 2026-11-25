import { createServer } from 'node:http';
import type { Server } from 'node:http';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { openPinned, compDocument, declaration, rootProps, checkpoint, phone, desktop } from '../test/fixtures/comp.ts';
import { MemoryCanvasHost } from '../test/fixtures/host.ts';
import { playerOptions } from '../test/fixtures/player.ts';
import { captureIdentity } from '../src/engine/checkpoints.ts';
import type { Command, Json } from '../src/engine/protocol.ts';

// A player export of a small flow comp, held in memory and served under the phone's own policy. The export is built the way the CLI
// builds it (`engine.exportCheckpoint(id, { player })`) and the bytes served are exactly the files of that plan plus its pinned assets.
export type Exported = { files: Map<string, Uint8Array | string>; entry: string };
const edit = (state: { branchId: string; revision: string }, id: string, operations: unknown[]): Command => ({ eventId: id, actorId: 'producer', scopeId: 'root', branchId: state.branchId, baseRevision: state.revision, transactionId: id, operations } as Command);
export async function exportFlowComp(): Promise<Exported> {
  const host = new MemoryCanvasHost(), initial = compDocument();
  const snapshotNode = { id: 'settings-name', type: 'TextField', props: { accessibilityLabel: 'Name', value: 'Ada', captureValue: true }, children: [] as string[] };
  // `captureValue` makes the TextField's typed value part of the checkpoint's interaction snapshot.
  initial.nodes['settings-name'] = snapshotNode;
  const { engine } = await openPinned(host, initial);
  const rig = engine as unknown as { options: { captureInteraction?: unknown } };
  rig.options.captureInteraction = async (revision: string) => ({ schemaVersion: 1, revision, controls: [{ nodeId: 'settings-name', identity: captureIdentity(snapshotNode), serializerVersion: 1, value: 'Grace' }] });
  const add = (id: string, type: string, props: Record<string, Json>, parentId: string, children: string[] = []) => ({ op: 'insert', parentId, beforeId: null, node: { id, type, props, children } });
  await engine.submit(edit(engine.state, 'build', [
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'about', type: 'VStack', props: { padding: 16 }, children: [] } },
    add('about-back', 'Button', { title: 'Back to home', navigate: 'home' }, 'about'),
    add('about-frame', 'ManagedHTML', { html: '<p id="managed">managed content</p>' }, 'about'),
    add('home-list', 'List', {}, 'home'),
    add('home-row', 'ListRow', { value: 'row', navigate: 'about', text: 'About this app' }, 'home-list'),
    add('home-check', 'Toggle', { accessibilityLabel: 'Subscribe' }, 'home'),
    add('home-name', 'TextField', { accessibilityLabel: 'Email', value: '' }, 'home'),
    add('home-off', 'Button', { title: 'Disabled link', navigate: 'about', disabled: true }, 'home'),
    add('settings-back', 'Button', { title: 'Back', navigate: 'home' }, 'settings'),
    { op: 'setProps', nodeId: 'home-go', set: { navigate: 'settings' }, unset: [] },
  ]));
  await engine.submit(rootProps(engine.state, declaration({ screens: [{ id: 'home', label: 'Home' }, { id: 'settings', label: 'Settings' }, { id: 'about', label: 'About' }] })));
  await engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'producer', checkpointId: 'flow-r1', scopeId: 'root', expectedRevision: engine.state.revision, label: 'flow', parentCheckpointId: null, capture: 'supported' });
  const plan = await engine.exportCheckpoint('flow-r1', await playerOptions());
  const files = new Map<string, Uint8Array | string>();
  for (const page of plan.html) files.set(page.path, page.html);
  for (const asset of plan.assets) files.set(asset.path, await host.getBlob('canvas-a', asset.blobHash));
  files.set('checkpoint.json', plan.checkpointJson);
  void checkpoint; void phone; void desktop;
  return { files, entry: plan.player! };
}
const production = fileURLToPath(new URL('../production/', import.meta.url));
// The viewer's own policy and document-start lockdown, read from the Swift source so a change there changes this test.
export async function phoneRules(): Promise<{ csp: string; lockdown: string }> {
  const source = await readFile(fileURLToPath(new URL('../../../Sources/FlightDeckMobile/VisualViewerScreen.swift', import.meta.url)), 'utf8');
  const csp = /static let contentSecurityPolicy = ((?:"[^"\n]*"\s*\+?\s*)+)/.exec(source)![1].split('+').map(part => /"([^"]*)"/.exec(part)![1]).join('');
  const lockdown = /static let lockdownScript = """\n([\s\S]*?)\n    """/.exec(source)![1];
  void production;
  // `fdvisual:` is the viewer's scheme; this test serves over http, where the same-origin source is `'self'`.
  return { csp: csp.replaceAll('fdvisual:', "'self'"), lockdown };
}
const types: Record<string, string> = { html: 'text/html', js: 'text/javascript', css: 'text/css', json: 'application/json' };
export async function serve(exported: Exported, csp: string | null): Promise<{ origin: string; requests: { method: string; path: string }[]; close: () => Promise<void> }> {
  const requests: { method: string; path: string }[] = [];
  const server: Server = createServer((req, res) => {
    const path = decodeURIComponent((req.url ?? '/').split('?')[0].slice(1));
    requests.push({ method: req.method ?? '', path });
    const body = exported.files.get(path);
    if (body === undefined) { res.statusCode = 404; res.end('not found'); return; }
    res.setHeader('Content-Type', types[path.split('.').pop()!] ?? 'application/octet-stream');
    if (csp) res.setHeader('Content-Security-Policy', csp);
    res.end(body);
  });
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address() as { port: number };
  return { origin: `http://127.0.0.1:${port}`, requests, close: () => new Promise<void>(resolve => server.close(() => resolve())) };
}
