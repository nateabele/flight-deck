import { test, expect, type BrowserContext, type Page } from '@playwright/test';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
import { adapterProjectFiles } from '../test/fixtures/adapter-project.ts';
const transport = await build({ entryPoints: ['browser/native-fixture.ts'], bundle: true, write: false, format: 'iife' });
const files = JSON.parse(await readFile('production/manifest.json', 'utf8')).files;
const resourceBytes = Object.fromEntries(await Promise.all(Object.keys(files).map(async file => [file, (await readFile('production/' + file)).toString('base64')])));
const project = adapterProjectFiles();
const b64 = (text: string) => Buffer.from(text).toString('base64');
type Lines = { lines: string[] };
// Node plays native code: it owns a second page (the "separate web view") that serves ONLY the project's build
// output, with the same envelope checks native code makes. The shell reaches it only through exposed bridge calls.
class AdapterHost {
  mountPayloads: any[] = []; page: Page | null = null; n = 0; instanceId = ''; nonce = ''; buildDir = ''; mounts = 0; regions: unknown[] = []; context: BrowserContext;
  constructor(context: BrowserContext) { this.context = context; }
  async spawn() {
    await this.page?.close().catch(() => {});
    this.n++; this.instanceId = `instance-${this.n}`; this.nonce = `nonce-${this.n}`; this.mounts++;
    const page = this.context.newPage ? await this.context.newPage() : null as never;
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      if (url.host !== 'adapter.test') return route.abort();
      const path = url.pathname === '/' ? 'index.html' : url.pathname.slice(1);
      const manifestRoute = url.pathname === '/api/orders' ? 'bundle/fixtures/orders.json' : 'bundle/' + path;
      const body = project[manifestRoute];
      if (typeof body !== 'string') return route.fulfill({ status: 404, body: 'refused' });
      return route.fulfill({ status: 200, body, contentType: manifestRoute.endsWith('.json') ? 'application/json' : manifestRoute.endsWith('.js') ? 'text/javascript' : manifestRoute.endsWith('.css') ? 'text/css' : 'text/html' });
    });
    await page.goto('https://adapter.test/');
    this.page = page;
  }
  info() { return { available: true, instanceId: this.instanceId, nonce: this.nonce, buildDir: this.buildDir }; }
  async bridge(method: string, payload: any): Promise<unknown> {
    const refuse = (code: string, message: string) => ({ __error: code, message });
    if (method === 'adapterInfo') return this.page ? this.info() : { available: true };
    if (method === 'adapterCurrent') return this.page ? this.info() : refuse('adapter_unavailable', 'No adapter is mounted');
    if (method === 'adapterMount') { this.mountPayloads.push(payload); this.buildDir = payload.buildDir; await this.spawn(); return this.info(); }
    if (method === 'adapterDispose') { await this.page?.close().catch(() => {}); this.page = null; return {}; }
    if (method === 'adapterRegion') { this.regions.push(payload); return {}; }
    if (method !== 'adapterCall' || !this.page) return refuse('adapter_request', 'unknown');
    const req = JSON.parse(payload);
    if (req.channel !== 'canvas-project-1') return refuse('adapter_request', 'channel');
    if (req.instance !== this.instanceId) return refuse('adapter_stale_instance', 'That adapter instance is no longer current.');
    if (req.nonce !== this.nonce) return refuse('adapter_request', 'nonce');
    if (['mount', 'apply', 'capture', 'restore', 'dispose'].includes(req.kind)) return this.page.evaluate(r => (window as any).flightdeckAdapter.handle(r), payload);
    const reply = (kind: string, extra: object) => JSON.stringify({ channel: req.channel, nonce: req.nonce, instance: req.instance, id: req.id, kind, ...extra });
    if (req.kind === 'resolve') return reply('resolved', { nodeId: req.payload.nodeId, bounds: await this.page.evaluate(id => { const el = document.querySelector(`[data-fd-node="${CSS.escape(id)}"]`); if (!el) return null; const r = el.getBoundingClientRect(); return { x: r.x, y: r.y, width: r.width, height: r.height }; }, req.payload.nodeId) });
    if (req.kind === 'pick') return reply('picked', await this.page.evaluate(([x, y]) => { const el = document.elementFromPoint(x, y)?.closest('[data-fd-node]'); if (!el) return { nodeId: null, bounds: null }; const r = el.getBoundingClientRect(); return { nodeId: el.getAttribute('data-fd-node'), bounds: { x: r.x, y: r.y, width: r.width, height: r.height } }; }, [req.payload.x, req.payload.y]));
    if (req.kind === 'highlight') return reply('highlighted', {});
    if (req.kind === 'pickmode') return reply('pickmode', { enabled: req.payload.enabled === true });
    if (req.kind === 'takepick') return reply('picked', { nodeId: null, bounds: null });
    return refuse('adapter_request', 'kind');
  }
}
async function boot(page: Page, context: BrowserContext) {
  const host = new AdapterHost(context);
  await page.exposeFunction('adapterBridge', (method: string, payload: unknown) => host.bridge(method, payload));
  await page.addInitScript({ content: `if(window===top){window.testResourceBytes=${JSON.stringify(resourceBytes)};${transport.outputFiles[0].text}}` });
  await page.goto('/production/index.html');
  await page.evaluate(async () => { await (window as any).flightdeckCanvas.boot({ canvasId: 'canvas-a', documentId: 'document-a', sessionId: 'session-a', lease: (window as any).testHost.lease }); });
  await page.evaluate(f => (window as any).setProject(f), project as never);
  return host;
}
const apply = (page: Page, command: unknown) => page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify(input))), command);
let seq = 0;
const stream = async (page: Page, records: object[], id = 's' + (++seq)) => page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.stream(JSON.stringify(input))) as Lines, { v: 1, stream: id, seq: 1, data: b64(records.map(r => JSON.stringify(r)).join('\n') + '\n') });
const screen = { id: 'screen', type: 'VStack', props: { gap: 8 }, kids: [
  { id: 'card', type: 'GroupBox', props: { title: 'Orders' }, kids: [{ id: 'orders', type: 'OrdersTable' }] },
  { id: 'row', type: 'HStack', kids: [{ id: 'name', type: 'TextField', props: { placeholder: 'Customer' } }, { id: 'save', type: 'Button', props: { title: 'Save', role: 'default' } }] }] };
// Only kit components: this one also renders in the shell's own preview.
const kitScreen = { id: 'screen', type: 'VStack', props: { gap: 8 }, kids: [{ id: 'title', type: 'Text', props: { text: 'Orders' } }, { id: 'save', type: 'Button', props: { title: 'Save', role: 'default' } }] };
const select = (page: Page, extra: object = {}) => page.evaluate(async input => {
  const discovered = JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify({ kind: 'project.discover' })));
  return JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify({ kind: 'project.adapter', adapter: 'isolated-web', manifestHash: discovered.hash, ...input })));
}, extra);

test('nothing runs until the isolated adapter is selected explicitly, with confirmation and a named build folder', async ({ page, context }) => {
  const host = await boot(page, context);
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...kitScreen }] }]);
  const discovered = await apply(page, { kind: 'project.discover' });
  expect(discovered.platform).toBe('web');
  expect(host.page).toBeNull(); expect(host.mounts).toBe(0);
  expect((await select(page, { buildDir: 'bundle' })).refusal.code).toBe('confirmation_required');
  expect((await select(page, { confirm: true })).refusal.code).toBe('build_dir_required');
  expect((await select(page, { confirm: true, buildDir: '../elsewhere' })).refusal.code).toBe('adapter_request');
  expect(host.page).toBeNull(); expect(host.mounts).toBe(0);
  await expect(page.frameLocator('iframe').locator('[data-node-id=save]')).toBeVisible();
});
test('selected, the project\'s own components render the authored nodes with project styling, provider and fixture data', async ({ page, context }) => {
  const host = await boot(page, context);
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...screen }] }]);
  const chosen = await select(page, { confirm: true, buildDir: 'bundle' });
  expect(chosen.refusal).toBeUndefined(); expect(chosen.capabilities).toMatchObject({ runsProjectCode: true, isolation: 'separate-webview' });
  expect(chosen.refs.map((r: { resourceId: string }) => r.resourceId)).toEqual(['project.adapter', 'project.bundle', 'project.manifest']);
  const adapter = host.page!;
  await expect(adapter.locator('[data-fd-node=save]')).toHaveText('Save');
  await expect(adapter.locator('[data-fd-node=save]')).toHaveClass(/pc-button/);
  expect(await adapter.locator('[data-fd-node=save]').evaluate(e => getComputedStyle(e).backgroundColor)).toBe('rgb(122, 47, 208)');   // the project's CSS variable from its theme provider
  expect(await adapter.evaluate(() => document.documentElement.getAttribute('data-theme'))).toBe('orders-light');
  await expect(adapter.locator('[data-fd-node=orders] tr')).toHaveCount(2);                  // rows from the declared fixture response
  await expect(adapter.locator('[data-fd-node=orders] td').first()).toHaveText('A-1001');
  // The shell's own preview frame is hidden and native code was told where the preview area is.
  expect(await page.locator('iframe').evaluate(e => getComputedStyle(e).visibility)).toBe('hidden');
  await expect.poll(() => host.regions.length).toBeGreaterThan(0);
  await expect(page.locator('#status')).toContainText('Orders dashboard');
  // The next committed record renders in the adapter, not in the hidden frame.
  const out = await stream(page, [{ id: 'edit-1', ops: [{ op: 'set', id: 'save', props: { title: 'Save changes' } }] }]);
  expect(JSON.parse(out.lines[0]).status).toBe('committed');
  await expect(adapter.locator('[data-fd-node=save]')).toHaveText('Save changes');
});
test('the adapter keeps a dirty local value across a patch, and a checkpoint captures it through the adapter', async ({ page, context }) => {
  const host = await boot(page, context);
  const form = { id: 'screen', type: 'VStack', kids: [{ id: 'name', type: 'TextField', props: { placeholder: 'Customer', captureValue: true } }, { id: 'save', type: 'Button', props: { title: 'Save' } }] };
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...form }] }]);
  await select(page, { confirm: true, buildDir: 'bundle' });
  await host.page!.locator('[data-fd-node=name]').fill('typed by the user');
  await stream(page, [{ id: 'edit-2', ops: [{ op: 'set', id: 'save', props: { title: 'Go' } }] }]);
  await expect(host.page!.locator('[data-fd-node=name]')).toHaveValue('typed by the user');
  const revision = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
  const made = await apply(page, { kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C1', scopeId: 'screen', expectedRevision: revision, label: 'C1', parentCheckpointId: null, capture: 'supported' });
  expect(made.refusal?.message).toBeUndefined();
  const inspected = await apply(page, { kind: 'checkpoint.inspect', checkpointId: 'C1' });
  expect(inspected.checkpoint.interactionSnapshotHash).toMatch(/^[0-9a-f]{64}$/);
});
test('when the adapter web process is replaced the new instance shows the committed revision and the shell engine is untouched', async ({ page, context }) => {
  const host = await boot(page, context);
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...screen }] }]);
  await select(page, { confirm: true, buildDir: 'bundle' });
  const seqBefore = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq);
  const old = host.instanceId;
  await host.spawn();                                               // native: the process ended and a new, empty instance was mounted
  expect(await host.page!.locator('[data-fd-node=save]').count()).toBe(0);
  expect(await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq)).toBe(seqBefore);
  const out = await stream(page, [{ id: 'edit-3', ops: [{ op: 'set', id: 'save', props: { title: 'After crash' } }] }]);
  expect(JSON.parse(out.lines[0]).status).toBe('committed');
  await expect(host.page!.locator('[data-fd-node=save]')).toHaveText('After crash');
  await expect(host.page!.locator('[data-fd-node=orders] tr')).toHaveCount(2);   // the whole committed screen, not only the last edit
  expect(host.instanceId).not.toBe(old);
  // A request that still names the old instance is refused and reaches nothing.
  const stale = await host.bridge('adapterCall', JSON.stringify({ channel: 'canvas-project-1', nonce: 'x', instance: old, id: 1, kind: 'apply', payload: {} })) as { __error: string };
  expect(stale.__error).toBe('adapter_stale_instance');
});
test('switching back to the built-in kit stops the adapter and the committed screen shows in the shell preview', async ({ page, context }) => {
  const host = await boot(page, context);
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...kitScreen }] }]);
  await select(page, { confirm: true, buildDir: 'bundle' });
  await stream(page, [{ id: 'edit-4', ops: [{ op: 'set', id: 'save', props: { title: 'Edited in adapter' } }] }]);
  const back = await apply(page, { kind: 'project.adapter', adapter: 'builtin-kit' });
  expect(back.refusal).toBeUndefined(); expect(host.page).toBeNull();
  expect(await page.locator('iframe').evaluate(e => getComputedStyle(e).visibility)).toBe('visible');
  await expect(page.frameLocator('iframe').locator('[data-node-id=save]')).toHaveText('Edited in adapter');
});

test('F1: the shell asks native code to mount exactly the pinned bundle: every file hash, bound to the recorded resource', async ({ page, context }) => {
  const host = await boot(page, context);
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...kitScreen }] }]);
  const chosen = await select(page, { confirm: true, buildDir: 'bundle' });
  const payload = host.mountPayloads[0];
  expect(payload.buildDir).toBe('bundle');
  expect(payload.files.length).toBeGreaterThanOrEqual(5);
  expect(payload.files.map((f: { path: string }) => f.path)).toContain('fixtures/orders.json');
  expect(payload.files.every((f: { sha256: string; bytes: number }) => /^[0-9a-f]{64}$/.test(f.sha256) && f.bytes > 0)).toBe(true);
  expect(chosen.refs.find((r: { resourceId: string }) => r.resourceId === 'project.bundle').version).toBe(`sha256:${payload.bundleHash.slice(0, 16)}`);
});
test('F2: when the adapter process is replaced the committed screen returns by itself, with no new command', async ({ page, context }) => {
  const host = await boot(page, context);
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...screen }] }]);
  await select(page, { confirm: true, buildDir: 'bundle' });
  const seqBefore = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq);
  await host.spawn();                                              // native: new, empty instance after the process ended
  await expect(host.page!.locator('[data-fd-node=save]')).toHaveText('Save', { timeout: 8000 });
  await expect(host.page!.locator('[data-fd-node=orders] tr')).toHaveCount(2);
  expect(await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq)).toBe(seqBefore);
  await expect(page.locator('#status')).not.toContainText('Recovering');
});
async function restoreScenario(page: Page, context: BrowserContext, policy: 'restore-captured' | 'preserve-compatible') {
  const host = await boot(page, context);
  const form = { id: 'screen', type: 'VStack', kids: [{ id: 'name', type: 'TextField', props: { placeholder: 'Customer', captureValue: true } }, { id: 'save', type: 'Button', props: { title: 'Save' } }] };
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...form }] }]);
  await select(page, { confirm: true, buildDir: 'bundle' });
  const field = host.page!.locator('[data-fd-node=name]');
  await field.fill('A');
  const revision = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
  expect((await apply(page, { kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C1', scopeId: 'screen', expectedRevision: revision, label: 'C1', parentCheckpointId: null, capture: 'supported' })).refusal).toBeUndefined();
  await field.fill('B');
  await stream(page, [{ id: 'later', ops: [{ op: 'set', id: 'save', props: { title: 'Later' } }] }]);
  const scope = await apply(page, { kind: 'scope.inspect', scopeId: 'screen' });
  const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'screen', expectedRevision: scope.revision, expectedScopeHash: scope.scopeHash, statePolicy: policy, insertion: null };
  const preview = await apply(page, { kind: 'restore.preview', request });
  expect(preview.plan.conflicts).toEqual([]);
  const done = await apply(page, { kind: 'restore.apply', request, planHash: preview.plan.planHash });
  expect(done.refusal).toBeUndefined();
  return { host, value: () => host.page!.locator('[data-fd-node=name]').inputValue(), done };
}
test('F5: restore-captured through the real restore pipeline puts the captured value back in the adapter', async ({ page, context }) => {
  const { value } = await restoreScenario(page, context, 'restore-captured');
  await expect.poll(value).toBe('A');
});
test('F5: preserve-compatible keeps the value the user has now', async ({ page, context }) => {
  const { value } = await restoreScenario(page, context, 'preserve-compatible');
  expect(await value()).toBe('B');
});
test('F6: Send comments after an isolated render freezes the revision the adapter actually rendered', async ({ page, context }) => {
  const host = await boot(page, context);
  await stream(page, [{ id: 'seed', ops: [{ op: 'add', to: 'root', ...kitScreen }] }]);
  await select(page, { confirm: true, buildDir: 'bundle' });
  await stream(page, [{ id: 'more', ops: [{ op: 'add', to: 'screen', id: 'extra', type: 'Text', props: { text: 'Added in the adapter' } }] }]);
  await expect(host.page!.locator('[data-fd-node=extra]')).toHaveText('Added in the adapter');
  const revision = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
  const comment = await apply(page, { kind: 'annotation.create', eventId: 'c1', actorId: 'canvas-user', threadId: 't1', nodeId: 'extra', subjectRevision: revision, text: 'Looks right', cropHash: null });
  expect(comment.refusal).toBeUndefined();
  await page.locator('#annotations button', { hasText: 'Send comments' }).click();
  await expect.poll(() => page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).feedback.length)).toBe(1);
  const contextHash = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).feedback[0].contextHash);
  const context1 = JSON.parse(await page.evaluate(h => new TextDecoder().decode((window as any).testHost.blobs.get(h)), contextHash));
  expect(context1.subjectRevision).toBe(revision);
});
