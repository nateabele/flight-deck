import { test, expect, type Page } from '@playwright/test';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
const transport = await build({ entryPoints: ['browser/native-fixture.ts'], bundle: true, write: false, format: 'iife' });
const files = JSON.parse(await readFile('production/manifest.json', 'utf8')).files;
const bytes = Object.fromEntries(await Promise.all(Object.keys(files).map(async f => [f, (await readFile('production/' + f)).toString('base64')])));
const apply = (page: Page, c: unknown) => page.evaluate(async c => JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify(c))), c);
const inspect = (page: Page) => page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()));
async function boot(page: Page) {
  await page.addInitScript({ content: `if(window===top){window.testResourceBytes=${JSON.stringify(bytes)};${transport.outputFiles[0].text}}` });
  await page.goto('/production/index.html');
  await page.evaluate(() => (window as any).flightdeckCanvas.boot({ canvasId: 'canvas-a', documentId: 'document-a', sessionId: 'session-a', lease: (window as any).testHost.lease }));
  const info = await inspect(page);
  await apply(page, { eventId: 'seed', actorId: 'a', transactionId: 'seed', branchId: 'main', baseRevision: info.state.revision, scopeId: 'root', operations: [
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'button', type: 'Button', props: { title: 'Act' }, children: [] } },
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'field', type: 'TextField', props: { placeholder: 'Public label' }, children: [] } },
  ] });
}
async function edit(page: Page, operations: unknown[], eventId = 'edit') { const s = (await inspect(page)).state; return apply(page, { eventId, actorId: 'a', transactionId: eventId, branchId: s.branchId, baseRevision: s.revision, scopeId: 'root', operations }); }
test('comment picker suppresses pointer and keyboard actions; reply resolve reopen preserve private input', async ({ page }) => {
  await boot(page); const frame = page.frameLocator('iframe'); const button = frame.locator('[data-node-id=button]');
  await button.evaluate(e => { (window as any).actions = 0; e.addEventListener('click', () => (window as any).actions++); });
  await frame.locator('[data-node-id=field]').fill('private-secret');
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await button.click(); await button.focus(); await button.press('Enter'); await button.press('Space');
  expect(await button.evaluate(() => (window as any).actions)).toBe(0);
  await page.getByLabel('Comment text', { exact: true }).fill('Please revise'); await page.getByRole('button', { name: 'Add comment', exact: true }).click();
  await expect(page.getByText('Please revise', { exact: true })).toBeVisible();
  await page.getByLabel('Reply text', { exact: true }).fill('Keep the label'); await page.getByRole('button', { name: 'Reply', exact: true }).click();
  await page.getByRole('button', { name: 'Resolve', exact: true }).click(); await page.getByRole('button', { name: 'Reopen', exact: true }).click();
  const info = await inspect(page); expect(info.annotations[0].status).toBe('open'); expect(info.annotations[0].replies[0].text).toBe('Keep the label');
  expect(await page.evaluate(() => JSON.stringify((window as any).testHost.bundle))).not.toContain('private-secret');
  expect(await page.evaluate(() => (window as any).testHost.receipts.size)).toBe(0);
});
test('comment typing retains shell focus and caret while keyed preview input moves during hotpatch', async ({ page }) => {
  await boot(page); const field = page.frameLocator('iframe').locator('[data-node-id=field]'); await field.fill('private');
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await field.click();
  const draft = page.getByLabel('Comment text', { exact: true }); await draft.fill('draft'); await draft.evaluate((e: HTMLTextAreaElement) => e.setSelectionRange(1, 3));
  await edit(page, [{ op: 'move', nodeId: 'field', parentId: 'root', beforeId: 'button' }]);
  await expect(draft).toBeFocused(); expect(await draft.evaluate((e: HTMLTextAreaElement) => [e.selectionStart, e.selectionEnd])).toEqual([1, 3]);
  await page.keyboard.type('X'); await expect(draft).toHaveValue('dXft');
});
test('actual rendered IME revision anchors comment after authored deletion', async ({ page }) => {
  await boot(page); const field = page.frameLocator('iframe').locator('[data-node-id=field]'); await field.focus(); const rendered = (await inspect(page)).state.revision;
  await field.evaluate(e => e.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true, data: 'あ' })));
  await edit(page, [{ op: 'remove', nodeId: 'field' }]); expect((await inspect(page)).state.revision).not.toBe(rendered);
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await field.click();
  await page.getByLabel('Comment text', { exact: true }).fill('Old displayed field'); await page.getByRole('button', { name: 'Add comment', exact: true }).click();
  const info = await inspect(page); expect(info.annotations[0].subjectRevision).toBe(rendered); expect(info.annotations[0].orphan).toBe(true);
});
test('real shell Send and Revise click mint intent; programmatic click cannot', async ({ page }) => {
  await boot(page); await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await page.frameLocator('iframe').locator('[data-node-id=button]').click();
  await page.getByLabel('Comment text', { exact: true }).fill('Review'); await page.getByRole('button', { name: 'Add comment', exact: true }).click();
  const send = page.getByRole('button', { name: 'Send comments', exact: true }); await send.evaluate((e: HTMLButtonElement) => e.click());
  expect(await page.evaluate(() => (window as any).testHost.receipts.size)).toBe(0);
  await send.click(); await expect.poll(() => page.evaluate(() => (window as any).testHost.receipts.size)).toBe(1);
  await page.getByRole('button', { name: 'Revise selection', exact: true }).click(); await expect.poll(() => page.evaluate(() => (window as any).testHost.receipts.size)).toBe(2);
});

for (const scale of [1, 2]) test(`CSS overlay follows iframe border, parent/child scroll, zoom/scale and clipping at DPR ${scale}`, async ({ browser }) => {
  const context = await browser.newContext({ deviceScaleFactor: scale, viewport: { width: 1400, height: 950 } }); const page = await context.newPage();
  await boot(page);
  await page.evaluate(() => { const frame = document.querySelector('iframe')!; frame.style.cssText = 'position:absolute;left:500px;top:200px;width:400px;height:300px;border:8px solid black;transform:scale(1.2);transform-origin:top left;zoom:1.1'; document.body.style.height = '1500px'; window.scrollTo(0, 40); });
  const button = page.frameLocator('iframe').locator('[data-node-id=button]');
  await button.evaluate(e => { document.body.style.cssText = 'height:1300px;zoom:1.25'; (e as HTMLElement).style.cssText = 'position:absolute;top:180px;left:40px;width:100px;height:30px'; window.scrollTo(0, 70); });
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await button.click(); await page.evaluate(() => window.scrollTo(0, 0));
  const check = async () => {
    await expect.poll(async () => {
      const child = await button.evaluate(e => { const r = e.getBoundingClientRect(); return { x: r.x, y: r.y, width: r.width, height: r.height }; });
      const expected = await page.locator('iframe').evaluate((f: HTMLIFrameElement, child) => {
        const r = f.getBoundingClientRect(), sx = r.width / f.offsetWidth, sy = r.height / f.offsetHeight;
        const contentX = r.x + f.clientLeft * sx, contentY = r.y + f.clientTop * sy;
        const left = contentX + child.x * sx, top = contentY + child.y * sy;
        // A scrolled node can be partly outside the child viewport. Compare the
        // visible intersection, not an unclipped rectangle above the iframe border.
        const x = Math.max(0, contentX, left), y = Math.max(0, contentY, top);
        const right = Math.min(innerWidth, contentX + f.clientWidth * sx, left + child.width * sx);
        const bottom = Math.min(innerHeight, contentY + f.clientHeight * sy, top + child.height * sy);
        return { x, y, width: right - x, height: bottom - y };
      }, child);
      const actual = await page.locator('#annotation-anchor').boundingBox();
      return actual ? Math.max(...(['x','y','width','height'] as const).map(key => Math.abs(actual[key] - expected[key]))) : 1000;
    }).toBeLessThan(1.5);
  };
  await check();
  await button.evaluate(() => window.scrollBy(0, 25)); await page.evaluate(() => window.scrollBy(0, 30)); await check();
  await button.evaluate(() => window.scrollTo(0, 900)); await expect(page.locator('#annotation-anchor')).toBeHidden();
  await context.close();
});

test('Send comments without a current pick freezes the actual rendered revision during IME lag', async ({ page }) => {
  await boot(page); const rendered = (await inspect(page)).state.revision;
  expect((await apply(page, { kind: 'annotation.create', eventId: 'existing-comment', actorId: 'user', threadId: 'existing', nodeId: 'field', subjectRevision: rendered, text: 'Existing thread', cropHash: null })).refusal).toBeUndefined();
  const field = page.frameLocator('iframe').locator('[data-node-id=field]'); await field.focus();
  await field.evaluate(e => e.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true, data: 'あ' })));
  await edit(page, [{ op: 'remove', nodeId: 'field' }]); expect((await inspect(page)).state.revision).not.toBe(rendered);
  await page.getByRole('button', { name: 'Send comments', exact: true }).click();
  await expect.poll(() => page.evaluate(() => (window as any).testHost.deliveries.length)).toBe(1);
  const context = await page.evaluate(() => { const host = (window as any).testHost; return JSON.parse(new TextDecoder().decode(host.blobs.get(host.deliveries[0].contextHash))); });
  expect(context.selection).toBeNull(); expect(context.subjectRevision).toBe(rendered); expect(context.threads[0].subjectRevision).toBe(rendered);
});

test('annotation geometry clips a node to its preview ScrollView before mapping into the shell', async ({ page }) => {
  await boot(page);
  await edit(page, [{ op: 'insert', parentId: 'root', beforeId: null, node: { id: 'clip', type: 'ScrollView', props: { height: 70, width: 140 }, children: [] } }, { op: 'move', nodeId: 'button', parentId: 'clip', beforeId: null }]);
  const button = page.frameLocator('iframe').locator('[data-node-id=button]');
  await button.evaluate(e => { (document.querySelector('[data-node-id=clip]') as HTMLElement).style.cssText='position:relative;height:70px;width:140px;overflow:hidden'; (e as HTMLElement).style.cssText='position:absolute;left:10px;top:50px;height:40px;width:100px'; });
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await page.evaluate(() => window.scrollTo(0, 0));
  await button.evaluate((e: HTMLElement) => e.click());
  const child = await button.evaluate(e => { const r=e.getBoundingClientRect(), clip=document.querySelector('[data-node-id=clip]')!.getBoundingClientRect();return { x: Math.max(r.x,clip.x), y:Math.max(r.y,clip.y), width:Math.min(r.right,clip.right)-Math.max(r.x,clip.x), height:Math.min(r.bottom,clip.bottom)-Math.max(r.y,clip.y) }; });
  expect(child.height).toBe(20);
  await expect.poll(async () => {
    const f=await page.locator('iframe').boundingBox(), marker=await page.locator('#annotation-anchor').boundingBox();
    if(!f||!marker)return 1000;
    return Math.max(Math.abs(marker.x-f.x-child.x),Math.abs(marker.y-f.y-child.y),Math.abs(marker.width-child.width),Math.abs(marker.height-child.height));
  }).toBeLessThan(1.5);
});
async function comment(page: Page) {
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await page.frameLocator('iframe').locator('[data-node-id=button]').click();
  await page.getByLabel('Comment text', { exact: true }).fill('Review'); await page.getByRole('button', { name: 'Add comment', exact: true }).click();
}
const receipts = (page: Page) => page.evaluate(() => (window as any).testHost.receipts.size);
for (const name of ['Send comments', 'Revise selection']) test(`a double click on ${name} sends exactly once and re-enables afterwards`, async ({ page }) => {
  await boot(page); await comment(page); await page.evaluate(() => { (window as any).intentDelay = 300; });
  const button = page.getByRole('button', { name, exact: true });
  await button.dblclick(); await expect(button).toBeDisabled();
  await expect.poll(() => receipts(page)).toBe(1); await expect(button).toBeEnabled(); await page.waitForTimeout(400);
  expect(await receipts(page)).toBe(1); expect(await page.evaluate(() => (window as any).intentCalls)).toBe(1);
});
for (const name of ['Send comments', 'Revise selection']) test(`${name}: the second click of a double click sends nothing even after a fast acknowledgment; later deliberate sends still work`, async ({ page }) => {
  await boot(page); await comment(page);
  const button = page.getByRole('button', { name, exact: true }); await button.scrollIntoViewIfNeeded();
  const box = (await button.boundingBox())!; const x = box.x + box.width / 2, y = box.y + box.height / 2;
  await page.mouse.click(x, y, { clickCount: 1 });
  await expect.poll(() => receipts(page)).toBe(1); await expect(button).toBeEnabled();
  // The first send is acknowledged before the second click of the same gesture arrives.
  await page.mouse.down({ clickCount: 2 }); await page.mouse.up({ clickCount: 2 }); await page.waitForTimeout(300);
  expect(await receipts(page)).toBe(1); expect(await page.evaluate(() => (window as any).intentCalls)).toBe(1);
  await page.waitForTimeout(400); await page.mouse.click(x, y, { clickCount: 1 });
  await expect.poll(() => receipts(page)).toBe(2);
  await button.focus(); await page.keyboard.press('Enter');
  await expect.poll(() => receipts(page)).toBe(3);
});
test('a failed send re-enables the buttons', async ({ page }) => {
  await boot(page); await comment(page); await page.evaluate(() => { (window as any).testHost.enabled = false; });
  const button = page.getByRole('button', { name: 'Send comments', exact: true });
  await button.click(); await expect(button).toBeEnabled();
});
test('a History-panel pick cannot become a comment anchor, and leaving Comment mode clears the pick', async ({ page }) => {
  await boot(page); const target = page.frameLocator('iframe').locator('[data-node-id=button]');
  await page.getByRole('button', { name: 'Pick scope', exact: true }).click(); await target.click();
  await page.getByLabel('Comment text', { exact: true }).fill('Wrong anchor'); await page.getByRole('button', { name: 'Add comment', exact: true }).click();
  expect((await inspect(page)).annotations).toHaveLength(0);
  await page.getByRole('button', { name: 'Pick scope', exact: true }).click();
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await target.click();
  await expect(page.getByText('button · rendered')).toBeVisible();
  await page.getByRole('button', { name: 'Comment mode', exact: true }).click(); await expect(page.getByText('button · rendered')).toHaveCount(0);
  await page.getByRole('button', { name: 'Add comment', exact: true }).click(); expect((await inspect(page)).annotations).toHaveLength(0);
});
test('inbox asks status only for non-terminal rows and renders context when a row is opened', async ({ page }) => {
  await boot(page); await comment(page); await page.getByRole('button', { name: 'Send comments', exact: true }).click(); await expect.poll(() => receipts(page)).toBe(1);
  const refresh = page.getByRole('button', { name: 'Check delivery status', exact: true });
  const calls = () => page.evaluate(() => (window as any).statusCalls ?? 0);
  const row = page.locator('details').first(); await expect(row.locator('summary')).toContainText('queued');
  const before = await calls(); await refresh.click(); await expect.poll(calls).toBe(before + 1);
  await page.evaluate(() => { const h = (window as any).testHost; h.receipts.set([...h.receipts.keys()][0], 'delivered'); });
  await refresh.click(); await expect(row.locator('summary')).toContainText('delivered');
  const settled = await calls(); await refresh.click(); await refresh.click(); await page.waitForTimeout(200); expect(await calls()).toBe(settled);
  await expect(row.locator('summary')).toContainText('delivered');
  expect(await row.locator('pre').textContent()).toBe(''); await row.locator('summary').click();
  await expect(row.locator('pre')).toContainText('"action": "send-comments"');
});
