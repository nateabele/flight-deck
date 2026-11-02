import { test, expect, type Page } from '@playwright/test';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
// The shell asks the preview which revision it shows before it renders a commit. When that one query goes unanswered (a busy machine can stall the
// preview for longer than the shell's 5 s wait) the commit is already durable: the shell must not report the commit as refused, and the preview must catch up.
const transport = await build({ entryPoints: ['browser/native-fixture.ts'], bundle: true, write: false, format: 'iife' });
const files = JSON.parse(await readFile('production/manifest.json', 'utf8')).files;
const resourceBytes = Object.fromEntries(await Promise.all(Object.keys(files).map(async file => [file, (await readFile('production/' + file)).toString('base64')])));
async function boot(page: Page) {
  await page.addInitScript({ content: `if(window===top){window.testResourceBytes=${JSON.stringify(resourceBytes)};${transport.outputFiles[0].text}}` });
  await page.goto('/production/index.html');
  await page.evaluate(async () => { await (window as any).flightdeckCanvas.boot({ canvasId: 'canvas-a', documentId: 'document-a', sessionId: 'session-a', lease: (window as any).testHost.lease }); });
}
const apply = (page: Page, command: unknown) => page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify(input))), command);
const head = (page: Page) => page.evaluate(() => { const s = JSON.parse((window as any).flightdeckCanvas.inspect()); return { revision: s.state.revision as string, lastSeq: s.lastSeq as number }; });
const insert = (revision: string, id: string, text: string) => ({ eventId: `e-${id}`, actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: revision, transactionId: `t-${id}`, operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id, type: 'text', props: { text }, children: [] } }] });
test('a preview that does not answer the revision query does not turn a durable commit into a refusal, and the next render catches it up', async ({ page }) => {
  test.setTimeout(60_000);
  // Registered before the shell's own listener, so it sees (and can swallow) a reply first. Armed later by `window.dropNextRevisionReply`.
  await page.addInitScript(() => {
    window.addEventListener('message', event => {
      const result = event.data?.result;
      if ((window as any).dropNextRevisionReply && event.data?.channel === 'canvas-preview-1' && result && Object.keys(result).join() === 'revision') { (window as any).dropNextRevisionReply = false; (window as any).droppedReply = true; event.stopImmediatePropagation(); }
    });
  });
  await boot(page);
  const first = await apply(page, insert((await head(page)).revision, 'a', 'one'));
  expect(first.refusal).toBeUndefined();
  await page.waitForTimeout(500);   // let the panels' own preview traffic from the first commit finish
  // Drop exactly one reply to the `revision` query on its way from the preview to the shell: from the shell's side, the preview did not answer.
  await page.evaluate(() => { (window as any).dropNextRevisionReply = true; });
  const started = Date.now();
  const second = await apply(page, insert((await head(page)).revision, 'b', 'two'));
  expect(await page.evaluate(() => (window as any).droppedReply), 'the reply was dropped').toBe(true);
  expect(Date.now() - started, 'the shell waited out its 5 s preview timeout').toBeGreaterThan(4500);
  expect(second.refusal, JSON.stringify(second.refusal)).toBeUndefined();
  expect((await head(page)).lastSeq).toBe(2);
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-node-id=b]')).toHaveText('two');
  const third = await apply(page, insert((await head(page)).revision, 'c', 'three'));
  expect(third.refusal).toBeUndefined();
  await expect(preview.locator('[data-node-id=c]')).toHaveText('three');
});
