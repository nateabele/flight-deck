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
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'sidebar', type: 'VStack', props: {}, children: [] } },
    { op: 'insert', parentId: 'sidebar', beforeId: null, node: { id: 'search', type: 'TextField', props: { value: 'C1', captureValue: true }, children: [] } },
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'main', type: 'text', props: { text: 'C1 sibling' }, children: [] } },
  ] });
}
async function cp(page: Page, id: string) {
  const info = await inspect(page);
  expect((await apply(page, { kind: 'checkpoint.create', eventId: `cp-${id}`, actorId: 'a', checkpointId: id, scopeId: 'root', expectedRevision: info.state.revision, label: id, parentCheckpointId: null, capture: null })).refusal).toBeUndefined();
}
async function edit(page: Page, id: string, value: string) {
  const info = await inspect(page);
  return apply(page, { eventId: id, actorId: 'a', transactionId: id, branchId: info.state.branchId, baseRevision: info.state.revision, scopeId: 'root', operations: [
    { op: 'setProps', nodeId: 'search', set: { value }, unset: [] }, { op: 'text', nodeId: 'main', text: 'retained sibling' },
  ] });
}
test('mounted history UI previews without commit, preserves dirty kit state, navigates forks and undoes restores', async ({ page }) => {
  await boot(page); await cp(page, 'C1'); await edit(page, 'wide', 'C2'); await cp(page, 'C2');
  await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
  const input = page.frameLocator('iframe').locator('body > main [data-node-id=search]');
  await input.fill('private dirty');
  await input.evaluate((e: HTMLInputElement) => e.setSelectionRange(2, 6));
  const seq = (await inspect(page)).lastSeq;
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  await expect(page.frameLocator('iframe').getByRole('heading', { name: 'After', exact: true })).toBeVisible();
  expect((await inspect(page)).lastSeq).toBe(seq);
  await page.getByRole('button', { name: 'Leave comparison', exact: true }).click();
  await expect(input).toHaveValue('private dirty');
  expect(await input.evaluate((e: HTMLInputElement) => [e.selectionStart, e.selectionEnd])).toEqual([2, 6]);
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  await expect(input).toHaveValue('private dirty');
  expect((await inspect(page)).state.nodes.search.props.value).toBe('C1');
  expect((await inspect(page)).state.nodes.main.props.text).toBe('retained sibling');
  await page.getByRole('button', { name: 'Forward', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  expect((await inspect(page)).state.nodes.search.props.value).toBe('C2');
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  await edit(page, 'alternate', 'C3'); await cp(page, 'C3');
  await page.getByLabel('Checkpoint', { exact: true }).selectOption('C1');
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  await page.getByRole('button', { name: 'Forward', exact: true }).click();
  await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status').filter({ hasText: 'multiple lineages' })).toBeVisible();
  await page.getByLabel('Forward lineage', { exact: true }).selectOption({ label: 'C2' });
  await page.getByRole('button', { name: 'Forward', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  expect((await inspect(page)).state.nodes.search.props.value).toBe('C2');
  await page.getByRole('button', { name: 'Undo restore', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  expect((await inspect(page)).state.nodes.search.props.value).toBe('C1');
  expect((await inspect(page)).state.nodes.main.props.text).toBe('retained sibling');
});
test('deleted scopes stay selectable and restoration requires explicit valid insertion; stale comparisons need another Apply', async ({ page }) => {
  await boot(page); await cp(page, 'C1');
  const info = await inspect(page);
  await apply(page, { eventId: 'delete', actorId: 'a', transactionId: 'delete', branchId: info.state.branchId, baseRevision: info.state.revision, scopeId: 'root', operations: [{ op: 'remove', nodeId: 'sidebar' }] });
  await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
  await page.getByLabel('Checkpoint', { exact: true }).selectOption('C1');
  await expect(page.getByRole('button', { name: 'Apply comparison', exact: true })).toBeDisabled();
  await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status').filter({ hasText: 'explicit insertion' })).toBeVisible();
  await page.getByLabel('Insertion parent', { exact: true }).selectOption('root');
  await page.getByLabel('Insertion anchor', { exact: true }).selectOption('main');
  await page.getByRole('button', { name: 'Refresh comparison', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  expect((await inspect(page)).state.nodes.root.children).toEqual(['sidebar', 'main']);
  await page.getByRole('button', { name: 'Undo restore', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  expect((await inspect(page)).state.nodes.sidebar).toBeUndefined();
});
test('history captured-state policy restores only explicit supported values after read-only comparison', async ({ page }) => {
  await boot(page);
  const input = page.frameLocator('iframe').locator('body > main [data-node-id=search]');
  await input.fill('explicit capture');
  const info = await inspect(page);
  await apply(page, { kind: 'checkpoint.create', eventId: 'capture', actorId: 'a', checkpointId: 'captured', scopeId: 'root', expectedRevision: info.state.revision, label: 'Captured', parentCheckpointId: null, capture: 'supported' });
  await edit(page, 'C2', 'new default'); await input.fill('current private typing');
  await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
  await page.getByLabel('State policy', { exact: true }).selectOption('restore-captured');
  await page.getByLabel('Checkpoint', { exact: true }).selectOption('captured');
  const seq = (await inspect(page)).lastSeq;
  // Comparison renderers have their own authored main nodes; address the mounted
  // live preview even while both comparison panes still exist during async Apply.
  await expect(input).toHaveCount(1);
  await page.getByRole('button', { name: 'Leave comparison', exact: true }).click();
  await expect(input).toHaveValue('current private typing'); expect((await inspect(page)).lastSeq).toBe(seq);
  await page.getByRole('button', { name: 'Refresh comparison', exact: true }).click();
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  await expect(input).toHaveValue('explicit capture');
  expect(await page.evaluate(() => (window as any).testHost.receipts.size)).toBe(0);
});
test('scope picking names the actual rendered revision during IME lag and ignores other message sources', async ({ page }) => {
  await boot(page); await cp(page, 'C1');
  const before = await inspect(page);
  const input = page.frameLocator('iframe').locator('body > main [data-node-id=search]');
  await input.fill('composing'); await input.evaluate(e => e.dispatchEvent(new CompositionEvent('compositionstart')));
  expect((await edit(page, 'behind-ime', 'committed default')).rendered.deferred).toBe(true);
  const committed = (await inspect(page)).state.revision; expect(committed).not.toBe(before.state.revision);
  await page.getByRole('button', { name: 'Pick scope', exact: true }).click();
  await input.click();
  await expect(page.getByLabel('History scope', { exact: true })).toHaveValue('search');
  await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText(`rendered revision ${before.state.revision}`);
  await page.evaluate(() => window.postMessage({ channel: 'canvas-preview-1', kind: 'selection.changed', nonce: 'forged', nodeId: 'main', subjectRevision: 'forged', bounds: { x: 0, y: 0, width: 10, height: 10 } }, '*'));
  await expect(page.getByLabel('History scope', { exact: true })).toHaveValue('search');
  await input.evaluate(e => e.dispatchEvent(new CompositionEvent('compositionend')));
  await expect(input).toHaveValue('committed default');
});
test('an authored change invalidates Apply and a fresh visible comparison needs a separate click', async ({ page }) => {
  await boot(page); await cp(page, 'C1'); await edit(page, 'C2', 'C2'); await cp(page, 'C2');
  await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  await edit(page, 'newer', 'newer');
  await expect(page.getByRole('button', { name: 'Apply comparison', exact: true })).toBeDisabled();
  await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('stale');
  const seq = (await inspect(page)).lastSeq;
  await page.getByRole('button', { name: 'Refresh comparison', exact: true }).click();
  expect((await inspect(page)).lastSeq).toBe(seq);
  expect((await inspect(page)).state.nodes.search.props.value).toBe('newer');
  await page.getByRole('button', { name: 'Apply comparison', exact: true }).click();
  expect((await inspect(page)).state.nodes.search.props.value).toBe('C2');
});
for (const initialPolicy of ['restore-captured', 'preserve-compatible'] as const) {
  test(`R2 changing reviewed policy ${initialPolicy} requires fresh comparison before Apply`, async ({ page }) => {
    await boot(page);
    const input = page.frameLocator('iframe').locator('body > main [data-node-id=search]');
    await input.fill('captured value'); const info = await inspect(page);
    await apply(page, { kind: 'checkpoint.create', eventId: 'capture', actorId: 'a', checkpointId: 'captured', scopeId: 'root', expectedRevision: info.state.revision, label: 'Captured', parentCheckpointId: null, capture: 'supported' });
    await edit(page, 'new-default', 'new default'); await input.fill('current private');
    await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
    await page.getByLabel('State policy', { exact: true }).selectOption(initialPolicy);
    await page.getByLabel('Checkpoint', { exact: true }).selectOption('captured');
    const applyButton = page.getByRole('button', { name: 'Apply comparison', exact: true });
    await expect(applyButton).toBeEnabled(); const seq = (await inspect(page)).lastSeq;
    const nextPolicy = initialPolicy === 'restore-captured' ? 'preserve-compatible' : 'restore-captured';
    await page.getByLabel('State policy', { exact: true }).selectOption(nextPolicy);
    await expect(applyButton).toBeDisabled(); expect((await inspect(page)).lastSeq).toBe(seq);
    await page.getByRole('button', { name: 'Leave comparison', exact: true }).click();
    await expect(input).toHaveValue('current private');
    await page.getByRole('button', { name: 'Refresh comparison', exact: true }).click();
    await expect(applyButton).toBeEnabled(); expect((await inspect(page)).lastSeq).toBe(seq);
    await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
    await expect(input).toHaveValue(nextPolicy === 'preserve-compatible' ? 'current private' : 'captured value');
    expect((await inspect(page)).lastSeq).toBe(seq + 1);
  });
}
for (const changedControl of ['Insertion parent', 'Insertion anchor']) test(`R2 ${changedControl} invalidates the reviewed request without committing`, async ({ page }) => {
  await boot(page);
  let info = await inspect(page);
  await apply(page, { eventId: 'holder', actorId: 'a', transactionId: 'holder', branchId: info.state.branchId, baseRevision: info.state.revision, scopeId: 'root', operations: [
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'holder', type: 'VStack', props: {}, children: [] } },
    { op: 'insert', parentId: 'holder', beforeId: null, node: { id: 'anchor', type: 'Text', props: { text: 'anchor' }, children: [] } },
  ] });
  await cp(page, 'C1'); info = await inspect(page);
  await apply(page, { eventId: 'delete', actorId: 'a', transactionId: 'delete', branchId: info.state.branchId, baseRevision: info.state.revision, scopeId: 'root', operations: [{ op: 'remove', nodeId: 'sidebar' }] });
  await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
  await page.getByLabel('Checkpoint', { exact: true }).selectOption('C1');
  await page.getByLabel('Insertion parent', { exact: true }).selectOption('root');
  await page.getByLabel('Insertion anchor', { exact: true }).selectOption('main');
  const refresh = page.getByRole('button', { name: 'Refresh comparison', exact: true });
  const applyButton = page.getByRole('button', { name: 'Apply comparison', exact: true });
  await refresh.click(); await expect(applyButton).toBeEnabled(); const seq = (await inspect(page)).lastSeq;
  await page.getByLabel(changedControl, { exact: true }).selectOption(changedControl === 'Insertion parent' ? 'holder' : '');
  await expect(applyButton).toBeDisabled(); expect((await inspect(page)).lastSeq).toBe(seq);
  await refresh.click(); await expect(applyButton).toBeEnabled(); expect((await inspect(page)).lastSeq).toBe(seq);
  if (changedControl === 'Insertion parent') {
    await page.getByLabel('Insertion anchor', { exact: true }).selectOption('anchor');
    await expect(applyButton).toBeDisabled(); expect((await inspect(page)).lastSeq).toBe(seq);
    await refresh.click(); await expect(applyButton).toBeEnabled(); expect((await inspect(page)).lastSeq).toBe(seq);
  }
  await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
  if (changedControl === 'Insertion parent') expect((await inspect(page)).state.nodes.holder.children).toEqual(['sidebar', 'anchor']);
  else expect((await inspect(page)).state.nodes.root.children).toEqual(['main', 'holder', 'sidebar']);
});
for (const target of ['forward', 'branch', 'scope'] as const) test(`R2 changing ${target} selection requires a comparison for the new target`, async ({ page }) => {
  await boot(page); await cp(page, 'C1'); await edit(page, 'wide', 'C2'); await cp(page, 'C2');
  await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  const applyButton = page.getByRole('button', { name: 'Apply comparison', exact: true });
  await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
  if (target === 'forward') {
    await edit(page, 'alternate', 'C3'); await cp(page, 'C3');
    await page.getByLabel('Checkpoint', { exact: true }).selectOption('C1');
    await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
    await page.getByLabel('Forward lineage', { exact: true }).selectOption({ label: 'C2' });
    await page.getByRole('button', { name: 'Forward', exact: true }).click();
    await expect(applyButton).toBeEnabled();
    await page.getByLabel('Forward lineage', { exact: true }).selectOption({ label: 'C3' });
  } else if (target === 'branch') {
    await page.getByLabel('Branch', { exact: true }).selectOption('main');
    await page.getByRole('button', { name: 'Compare branch tip', exact: true }).click();
    await expect(applyButton).toBeEnabled();
    await page.getByLabel('Branch', { exact: true }).selectOption((await inspect(page)).state.branchId);
  } else {
    await page.getByLabel('Checkpoint', { exact: true }).selectOption('C2');
    await expect(applyButton).toBeEnabled();
    await page.getByLabel('History scope', { exact: true }).selectOption('main');
  }
  await expect(applyButton).toBeDisabled(); const seq = (await inspect(page)).lastSeq;
  await page.getByRole('button', { name: 'Refresh comparison', exact: true }).click();
  await expect(applyButton).toBeEnabled(); expect((await inspect(page)).lastSeq).toBe(seq);
  await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
  expect((await inspect(page)).state.nodes.search.props.value).toBe(target === 'forward' ? 'C3' : 'C1');
});
test('R1 production history UI retains an edit after an intervening sibling mutation', async ({ page }) => {
  await boot(page); await cp(page, 'C1'); await edit(page, 'wide', 'C2'); await cp(page, 'C2');
  await page.getByLabel('History scope', { exact: true }).selectOption('sidebar');
  await page.getByRole('button', { name: 'Back', exact: true }).click();
  const applyButton = page.getByRole('button', { name: 'Apply comparison', exact: true });
  await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
  for (const [id, scopeId, operations] of [
    ['main-only', 'main', [{ op: 'text', nodeId: 'main', text: 'interleaved sibling' }]],
    ['alternate-after-sibling', 'sidebar', [{ op: 'setProps', nodeId: 'search', set: { value: '240' }, unset: [] }]],
  ] as const) {
    const info = await inspect(page);
    expect((await apply(page, { eventId: id, actorId: 'a', transactionId: id, branchId: info.state.branchId, baseRevision: info.state.revision, scopeId, operations })).refusal).toBeUndefined();
  }
  await page.getByLabel('Checkpoint', { exact: true }).selectOption('C1');
  await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
  const seq = (await inspect(page)).lastSeq;
  await page.getByRole('button', { name: 'Forward', exact: true }).click();
  await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('multiple lineages');
  expect((await inspect(page)).lastSeq).toBe(seq);
  await page.getByLabel('Forward lineage', { exact: true }).selectOption({ label: 'Edit alternate-after-sibling' });
  await page.getByRole('button', { name: 'Forward', exact: true }).click();
  await expect(applyButton).toBeEnabled(); expect((await inspect(page)).lastSeq).toBe(seq);
  await applyButton.click(); await expect(page.getByRole('region', { name: 'Canvas history', exact: true }).getByRole('status')).toContainText('Restore committed');
  expect((await inspect(page)).state.nodes.search.props.value).toBe('240');
  expect((await inspect(page)).state.nodes.main.props.text).toBe('interleaved sibling');
});
