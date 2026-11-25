import { test, expect, type Page } from '@playwright/test';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';

// Play mode in the real production shell: a toggle in the header, the preview frame switches screens when a flow control is activated,
// inputs respond locally, and nothing reaches the engine or the host (no append, no blob, no delivery).
const transport = await build({ entryPoints: ['browser/native-fixture.ts'], bundle: true, write: false, format: 'iife' });
const files = JSON.parse(await readFile('production/manifest.json', 'utf8')).files;
const resourceBytes = Object.fromEntries(await Promise.all(Object.keys(files).map(async file => [file, (await readFile('production/' + file)).toString('base64')])));
async function boot(page: Page) {
  await page.addInitScript({ content: `if(window===top){window.testResourceBytes=${JSON.stringify(resourceBytes)};${transport.outputFiles[0].text}}` });
  await page.goto('/production/index.html');
  await page.evaluate(async () => { await (window as any).flightdeckCanvas.boot({ canvasId: 'canvas-a', documentId: 'document-a', sessionId: 'session-a', lease: (window as any).testHost.lease }); });
}
const apply = (page: Page, command: unknown) => page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify(input))), command);
const revision = (page: Page) => page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
let n = 0;
async function edit(page: Page, operations: unknown[]) {
  const id = `play-${++n}`;
  return apply(page, { eventId: id, actorId: 'a', transactionId: id, branchId: 'main', baseRevision: await revision(page), scopeId: 'root', operations });
}
const node = (id: string, type: string, props: Record<string, unknown>, parentId: string) => ({ op: 'insert', parentId, beforeId: null, node: { id, type, props, children: [] } });
async function comp(page: Page) {
  await boot(page);
  const a = await edit(page, [node('home', 'VStack', {}, 'root'), node('settings', 'VStack', {}, 'root'),
    node('go', 'Button', { title: 'Open settings' }, 'home'), node('name', 'TextField', { accessibilityLabel: 'Name', value: '' }, 'home'),
    node('back', 'Button', { title: 'Back' }, 'settings')]);
  expect(a.refusal).toBeUndefined();
  const b = await edit(page, [{ op: 'setProps', nodeId: 'root', set: { screens: [{ id: 'home', label: 'Home' }, { id: 'settings', label: 'Settings' }] }, unset: [] },
    { op: 'setProps', nodeId: 'go', set: { navigate: 'settings' }, unset: [] }, { op: 'setProps', nodeId: 'back', set: { navigate: 'home' }, unset: [] }]);
  expect(b.refusal).toBeUndefined(); expect(b.rendered.error).toBeUndefined();
}
const preview = (page: Page) => page.frameLocator('iframe');
// Entering Play hides the side panels, which moves the preview frame. Wait until the shell confirmed Play and the layout has settled before using the comp,
// or a click can land where a control was a frame ago (the cause of an occasional lost click in the first versions of these specs).
async function enterPlay(page: Page) {
  await page.locator('#play').click();
  await expect(page.locator('body')).toHaveAttribute('data-play', '');
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve(0)))));
}

test('edit mode shows every screen; Play shows the entry screen, follows a flow, takes input locally, and issues no command', async ({ page }) => {
  await comp(page);
  await page.evaluate(() => { const w = window as any, post = w.webkit.messageHandlers.canvas.postMessage; w.transportCalls = []; w.webkit.messageHandlers.canvas.postMessage = (json: string) => { w.transportCalls.push(JSON.parse(json).method); return post(json); }; });
  const before = { revision: await revision(page), seq: await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq), journal: await page.evaluate(() => (window as any).testHost.bundle.lastSeq) };
  // Edit mode: unchanged, both screens are drawn.
  await expect(preview(page).locator('[data-node-id="go"]')).toBeVisible(); await expect(preview(page).locator('[data-node-id="back"]')).toBeVisible();
  const play = page.locator('#play');
  await expect(play).toHaveAttribute('aria-pressed', 'false');
  await enterPlay(page);
  await expect(play).toHaveAttribute('aria-pressed', 'true');
  await expect(preview(page).locator('[data-node-id="back"]')).toBeHidden(); await expect(preview(page).locator('[data-node-id="go"]')).toBeVisible();
  await preview(page).locator('[data-node-id="name"]').fill('typed in play');
  await preview(page).locator('[data-node-id="go"]').click();
  await expect(preview(page).locator('[data-node-id="back"]')).toBeVisible(); await expect(preview(page).locator('[data-node-id="go"]')).toBeHidden();
  await preview(page).locator('[data-node-id="back"]').click();
  await expect(preview(page).locator('[data-node-id="name"]')).toHaveValue('typed in play');
  // Nothing was committed: same revision, same journal, and the only transport traffic is none at all.
  expect(await revision(page)).toBe(before.revision);
  expect(await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq)).toBe(before.seq);
  expect(await page.evaluate(() => (window as any).testHost.bundle.lastSeq)).toBe(before.journal);
  expect(await page.evaluate(() => (window as any).transportCalls)).toEqual([]);
  // Back to edit mode: every screen again, and the typed value is still only a local control value.
  await play.click();
  await expect(play).toHaveAttribute('aria-pressed', 'false');
  await expect(preview(page).locator('[data-node-id="back"]')).toBeVisible(); await expect(preview(page).locator('[data-node-id="go"]')).toBeVisible();
  expect(await revision(page)).toBe(before.revision);
});

test('a committed edit while playing keeps the screen being played', async ({ page }) => {
  await comp(page);
  await enterPlay(page);
  // Edit mode draws every screen, so wait for Play to have taken effect before using the comp.
  await expect(preview(page).locator('[data-node-id="back"]')).toBeHidden();
  await preview(page).locator('[data-node-id="go"]').click();
  await expect(preview(page).locator('[data-node-id="back"]')).toBeVisible();
  await edit(page, [{ op: 'setProps', nodeId: 'back', set: { title: 'Back home' }, unset: [] }]);
  await expect(preview(page).locator('[data-node-id="back"]')).toHaveText('Back home');
  await expect(preview(page).locator('[data-node-id="go"]')).toBeHidden();
});

test('while playing, the history and comment panels that could edit are out of the way', async ({ page }) => {
  await comp(page);
  await expect(page.locator('#annotations')).toBeVisible();
  await page.locator('#play').click();
  await expect(page.locator('#annotations')).toBeHidden(); await expect(page.locator('#history')).toBeHidden();
  await page.locator('#play').click();
  await expect(page.locator('#annotations')).toBeVisible();
});

// Entering Play from an open history comparison ends the comparison first (the canvas being played is the live one, not the inert Before/After
// panes), keeps local control values, and commits nothing. A comparison that answers after Play was entered must not bring the panes back.
async function checkpointAndEdit(page: Page) {
  const info = JSON.parse(await page.evaluate(() => (window as any).flightdeckCanvas.inspect()));
  const cp = await apply(page, { kind: 'checkpoint.create', eventId: `cp-${++n}`, actorId: 'a', checkpointId: `C${n}`, scopeId: 'root', expectedRevision: info.state.revision, label: 'C', parentCheckpointId: null, capture: null });
  expect(cp.refusal).toBeUndefined();
  await edit(page, [{ op: 'setProps', nodeId: 'go', set: { title: 'Open the settings' }, unset: [] }]);
}
const panes = (page: Page) => preview(page).locator('#history-comparison > section');
const seqOf = (page: Page) => page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq);

test('Play from an open history comparison ends the comparison, keeps typed values, commits nothing, and Edit does not bring it back', async ({ page }) => {
  await comp(page); await checkpointAndEdit(page);
  await preview(page).locator('[data-node-id="name"]').fill('typed before the comparison');
  await page.getByLabel('History scope', { exact: true }).selectOption('root');
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  await expect(panes(page)).toHaveCount(2);
  await expect(preview(page).locator('main').first()).toBeHidden();
  const seq = await seqOf(page);
  await page.evaluate(() => { const w = window as any, post = w.webkit.messageHandlers.canvas.postMessage; w.transportCalls = []; w.webkit.messageHandlers.canvas.postMessage = (json: string) => { w.transportCalls.push(JSON.parse(json).method); return post(json); }; });
  await enterPlay(page);
  await expect(panes(page)).toHaveCount(0);
  await expect(preview(page).locator('[data-node-id="go"]')).toBeVisible();
  await expect(preview(page).locator('[data-node-id="back"]')).toBeHidden();
  await expect(preview(page).locator('[data-node-id="name"]')).toHaveValue('typed before the comparison');
  await preview(page).locator('[data-node-id="go"]').click();
  await expect(preview(page).locator('[data-node-id="back"]')).toBeVisible();
  expect(await seqOf(page)).toBe(seq);
  expect(await page.evaluate(() => (window as any).transportCalls)).toEqual([]);
  await page.locator('#play').click();
  await expect(panes(page)).toHaveCount(0);
  await expect(preview(page).locator('[data-node-id="name"]')).toHaveValue('typed before the comparison');
  await expect(page.getByRole('button', { name: 'Apply comparison', exact: true })).toBeDisabled();
  expect(await seqOf(page)).toBe(seq);
});

test('a comparison that answers after Play was entered neither re-opens the panes nor hides the playable canvas', async ({ page }) => {
  await comp(page); await checkpointAndEdit(page);
  await page.getByLabel('History scope', { exact: true }).selectOption('root');
  // Hold the engine's history.preview reply so the panel's comparison message reaches the preview after Play.
  await page.evaluate(() => { const api = (window as any).flightdeckCanvas, real = api.apply.bind(api); api.apply = async (json: string) => { const reply = await real(json); if (json.includes('history.preview')) await new Promise(r => setTimeout(r, 600)); return reply; }; });
  const seq = await seqOf(page);
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  await enterPlay(page);
  await expect(page.locator('#play')).toHaveAttribute('aria-pressed', 'true');
  await page.waitForTimeout(1200);
  await expect(panes(page)).toHaveCount(0);
  await expect(preview(page).locator('[data-node-id="go"]')).toBeVisible();
  await preview(page).locator('[data-node-id="go"]').click();
  await expect(preview(page).locator('[data-node-id="back"]')).toBeVisible();
  await page.locator('#play').click();
  await expect(panes(page)).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Apply comparison', exact: true })).toBeDisabled();
  expect(await seqOf(page)).toBe(seq);
});
