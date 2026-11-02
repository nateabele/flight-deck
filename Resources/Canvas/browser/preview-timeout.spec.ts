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
// Two unanswered revision queries leave the applied revision unknown. That is not "the preview shows nothing yet": a restore-captured restore must still deliver its captured
// values once the revision is established, and a restore the preview already shows must not be delivered again over what the user has typed since.
async function restoreScenario(page: Page) {
  await page.addInitScript(() => {
    window.addEventListener('message', event => {
      const result = event.data?.result;
      if ((window as any).dropRevisionReplies > 0 && event.data?.channel === 'canvas-preview-1' && result && Object.keys(result).join() === 'revision') { (window as any).dropRevisionReplies--; (window as any).droppedReplies = ((window as any).droppedReplies ?? 0) + 1; event.stopImmediatePropagation(); }
    });
  });
  await boot(page);
  const seed = await head(page);
  await apply(page, { eventId: 'seed', actorId: 'a', transactionId: 'seed', branchId: 'main', baseRevision: seed.revision, scopeId: 'root', operations: [
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'sidebar', type: 'VStack', props: {}, children: [] } },
    { op: 'insert', parentId: 'sidebar', beforeId: null, node: { id: 'search', type: 'TextField', props: { value: 'default', captureValue: true }, children: [] } },
  ] });
  const input = page.frameLocator('iframe').locator('[data-node-id=search]');
  await input.fill('captured B');
  const info = () => apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
  await apply(page, { kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: (await info()).revision, label: 'C1', parentCheckpointId: null, capture: 'supported' });
  const edited = await info();
  await apply(page, { eventId: 'edit', actorId: 'a', transactionId: 'edit', branchId: edited.branchId, baseRevision: edited.revision, scopeId: 'sidebar', operations: [{ op: 'setProps', nodeId: 'search', set: { value: 'edited default' }, unset: [] }] });
  await input.fill('dirty C');
  const current = await info();
  const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: current.revision, expectedScopeHash: current.scopeHash, statePolicy: 'restore-captured', insertion: null };
  const preview = await apply(page, { kind: 'restore.preview', request }); expect(preview.plan.conflicts).toEqual([]);
  await page.waitForTimeout(500);
  return { input, command: { kind: 'restore.apply', request, planHash: preview.plan.planHash } };
}
const drop = (page: Page, count: number) => page.evaluate(n => { (window as any).droppedReplies = 0; (window as any).dropRevisionReplies = n; }, count);
test('two unanswered revision queries keep the restore-captured presentation: the captured value arrives once the revision is known', async ({ page }) => {
  test.setTimeout(90_000);
  const { input, command } = await restoreScenario(page);
  await drop(page, 2);
  const restored = await apply(page, command);
  expect(await page.evaluate(() => (window as any).droppedReplies), 'both revision replies were dropped').toBe(2);
  expect(restored.refusal, JSON.stringify(restored.refusal)).toBeUndefined();
  expect(restored.rendered?.error, 'an unknown revision is an explicit render refusal, not a presentation-less render').toBeTruthy();
  await expect(input).toHaveValue('dirty C');
  const retry = await apply(page, command); expect(retry.duplicate).toBe(true);
  await expect(input).toHaveValue('captured B');
  await input.fill('typed after'); expect((await apply(page, command)).duplicate).toBe(true);
  await expect(input).toHaveValue('typed after');
});
test('two unanswered revision queries after the restore is already shown do not deliver its captures over newer typing', async ({ page }) => {
  test.setTimeout(90_000);
  const { input, command } = await restoreScenario(page);
  expect((await apply(page, command)).refusal).toBeUndefined();
  await expect(input).toHaveValue('captured B');
  await input.fill('dirty C');
  await drop(page, 2);
  expect((await apply(page, command)).duplicate).toBe(true);
  expect(await page.evaluate(() => (window as any).droppedReplies)).toBe(2);
  await expect(input).toHaveValue('dirty C');
  expect((await apply(page, command)).duplicate).toBe(true);
  await expect(input).toHaveValue('dirty C');
});
