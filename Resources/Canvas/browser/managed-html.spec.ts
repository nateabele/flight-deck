import { test, expect, type Page } from '@playwright/test';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
const transport = await build({ entryPoints: ['browser/native-fixture.ts'], bundle: true, write: false, format: 'iife' });
const files = JSON.parse(await readFile('production/manifest.json', 'utf8')).files;
const resourceBytes = Object.fromEntries(await Promise.all(Object.keys(files).map(async file => [file, (await readFile('production/' + file)).toString('base64')])));
async function boot(page: Page) {
  await page.addInitScript({ content: `if(window===top){window.testResourceBytes=${JSON.stringify(resourceBytes)};${transport.outputFiles[0].text}}` });
  await page.goto('/production/index.html');
  await page.evaluate(async () => { await (window as any).flightdeckCanvas.boot({ canvasId: 'canvas-a', documentId: 'document-a', sessionId: 'session-a', lease: (window as any).testHost.lease }); });
}
const apply = (page: Page, command: unknown) => page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify(input))), command);
async function revision(page: Page) { return page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision); }
let n = 0;
async function add(page: Page, id: string, props: Record<string, unknown>) {
  return apply(page, { eventId: `add-${id}-${++n}`, actorId: 'a', transactionId: `add-${id}-${n}`, branchId: 'main', baseRevision: await revision(page), scopeId: 'root',
    operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id, type: 'ManagedHTML', props, children: [] } }] });
}
async function set(page: Page, id: string, props: Record<string, unknown>) {
  return apply(page, { eventId: `set-${id}-${++n}`, actorId: 'a', transactionId: `set-${id}-${n}`, branchId: 'main', baseRevision: await revision(page), scopeId: 'root',
    operations: [{ op: 'setProps', nodeId: id, set: props, unset: [] }] });
}
test('fragment markup renders but its scripts and handlers never run', async ({ page }) => {
  await boot(page);
  const ack = await add(page, 'm', { html: '<p id="x">before</p><button id="b" onclick="document.getElementById(\'x\').textContent=\'clicked\'">go</button><script>document.getElementById("x").textContent="after"</script>', mode: 'fragment', height: 100 });
  expect(ack.rendered.error).toBeUndefined();
  const frame = page.frameLocator('iframe').locator('[data-node-id=m]');
  await expect(frame).toHaveAttribute('data-managed-scripts', 'blocked');
  // Sandboxed with no allow-* token at all: no scripts, no same-origin, no forms, no top navigation.
  expect(await frame.getAttribute('sandbox')).toBe('');
  const inner = page.frameLocator('iframe').frameLocator('[data-node-id=m]');
  await expect(inner.locator('#x')).toHaveText('before');
  await inner.locator('#b').click();
  await expect(inner.locator('#x')).toHaveText('before');
});
test('a full document is also script-less in the built-in renderer, with the policy applied first', async ({ page }) => {
  await boot(page);
  await add(page, 'doc', { html: '<!doctype html><html><head><title>t</title></head><body><p id="x">before</p><img id="i" src="data:image/gif;base64,R0lGODlhAQABAAAAACw="><script>document.getElementById("x").textContent="after"</script></body></html>', mode: 'document' });
  const frame = page.frameLocator('iframe').locator('[data-node-id=doc]');
  await expect(frame).toHaveAttribute('data-managed-mode', 'document');
  const inner = page.frameLocator('iframe').frameLocator('[data-node-id=doc]');
  await expect(inner.locator('#x')).toHaveText('before');
  expect(await inner.locator('#i').evaluate((e: HTMLImageElement) => e.complete && e.naturalWidth)).toBe(0);
});
test('changed markup is an explicit reload; other prop changes keep the frame', async ({ page }) => {
  await boot(page);
  await add(page, 'm', { html: '<p>one</p>', mode: 'fragment' });
  const element = page.frameLocator('iframe').locator('[data-node-id=m]');
  await element.evaluate(e => { (window as any).kept = e; });
  const resize = await set(page, 'm', { height: 220 });
  expect(resize.rendered.resets).toEqual([]);
  expect(await element.evaluate(e => (window as any).kept === e)).toBe(true);
  const reload = await set(page, 'm', { html: '<p>two</p>' });
  expect(reload.rendered.resets).toEqual([{ nodeId: 'm', reason: 'managed HTML reloaded' }]);
  await expect(page.frameLocator('iframe').frameLocator('[data-node-id=m]').locator('p')).toHaveText('two');
});
test('managed HTML refuses oversized, mistyped or extra props and keeps the last good preview', async ({ page }) => {
  await boot(page);
  await add(page, 'm', { html: '<p>ok</p>' });
  for (const props of [{ html: 'x'.repeat(262145) }, { html: 7 }, { src: 'https://example.com' }, { mode: 'script' }]) {
    const out = await set(page, 'm', props);
    expect(out.rendered?.error ?? out.refusal?.message).toMatch(/invalid_prop|unsupported_prop/);
  }
  await expect(page.frameLocator('iframe').frameLocator('[data-node-id=m]').locator('p')).toHaveText('ok');
});
