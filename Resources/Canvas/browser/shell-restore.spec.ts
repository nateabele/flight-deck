import { test, expect, type Page } from '@playwright/test';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
import { hashJson } from '../src/engine/hash.ts';
const transport = await build({ entryPoints: ['browser/native-fixture.ts'], bundle: true, write: false, format: 'iife' });
const files = JSON.parse(await readFile('production/manifest.json', 'utf8')).files;
const resourceBytes = Object.fromEntries(await Promise.all(Object.keys(files).map(async file => [file, (await readFile('production/' + file)).toString('base64')])));
async function apply(page: Page, command: unknown) {
  return page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify(input))), command);
}
async function boot(page: Page) {
  await page.addInitScript({ content: `if(window===top){window.testResourceBytes=${JSON.stringify(resourceBytes)};${transport.outputFiles[0].text}}` });
  await page.goto('/production/index.html');
  await page.evaluate(async () => { await (window as any).flightdeckCanvas.boot({ canvasId: 'canvas-a', documentId: 'document-a', sessionId: 'session-a', lease: (window as any).testHost.lease }); });
}
for (const statePolicy of ['preserve-compatible', 'restore-captured'] as const) {
  test(`R1 production shell ambiguous restore / rendered duplicate / later edit: ${statePolicy}`, async ({ page }) => {
    await boot(page);
    const revision = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
    await apply(page, { eventId: 'seed', actorId: 'a', transactionId: 'seed', branchId: 'main', baseRevision: revision, scopeId: 'root', operations: [
      { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'sidebar', type: 'VStack', props: {}, children: [] } },
      { op: 'insert', parentId: 'sidebar', beforeId: null, node: { id: 'search', type: 'TextField', props: { value: 'C1 default', captureValue: statePolicy === 'restore-captured' }, children: [] } },
    ] });
    const input = page.frameLocator('iframe').locator('[data-node-id=search]');
    if (statePolicy === 'restore-captured') await input.fill('captured C1');
    const c1 = await apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
    await apply(page, { kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: c1.revision, label: 'C1', parentCheckpointId: null, capture: statePolicy === 'restore-captured' ? 'supported' : null });
    const edit = async (id: string, value: string) => {
      const info = await apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
      return apply(page, { eventId: id, actorId: 'a', transactionId: id, branchId: info.branchId, baseRevision: info.revision, scopeId: 'sidebar', operations: [{ op: 'setProps', nodeId: 'search', set: { value }, unset: [] }] });
    };
    await edit('C2', 'C2 default'); await input.fill('unsent current');
    await input.evaluate((e: HTMLInputElement) => e.setSelectionRange(2, 6, 'backward'));
    const info = await apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
    const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: info.revision, expectedScopeHash: info.scopeHash, statePolicy, insertion: null };
    const preview = await apply(page, { kind: 'restore.preview', request }); expect(preview.plan.conflicts).toEqual([]);
    const command = { kind: 'restore.apply', request, planHash: preview.plan.planHash };
    await page.evaluate(() => { (window as any).testHost.loseAck = true; });
    expect((await apply(page, command)).refusal.message).toContain('ack-lost'); await expect(input).toHaveValue('unsent current');
    const retry = await apply(page, command); expect(retry.duplicate).toBe(true);
    await expect(input).toHaveValue(statePolicy === 'restore-captured' ? 'captured C1' : 'unsent current');
    if (statePolicy === 'preserve-compatible') expect(await input.evaluate((e: HTMLInputElement) => [e.selectionStart, e.selectionEnd, e.selectionDirection])).toEqual([2, 6, 'backward']);
    await input.fill('newer local typing'); expect((await apply(page, command)).duplicate).toBe(true); await expect(input).toHaveValue('newer local typing');
    await edit('later', 'later authored'); await input.fill('latest typing');
    expect((await apply(page, command)).duplicate).toBe(true); await expect(input).toHaveValue('latest typing');
    await page.evaluate(() => { (window as any).testHost.loseAck = true; });
    expect((await edit('later-lost', 'last authored')).refusal.message).toContain('ack-lost');
    expect((await apply(page, command)).duplicate).toBe(true); await expect(input).toHaveValue('last authored');
    expect(await page.evaluate(() => (window as any).testHost.bundle.lastSeq)).toBe(6);
    expect(await page.evaluate(() => (window as any).testHost.receipts.size)).toBe(0);
  });
}
test('R2 Label.forId is a real association before and after scoped restore', async ({ page }) => {
  await page.goto('/'); await page.evaluate(async () => {
    const w = window as any; await w.bootEngine(); const e = w.engine;
    const edit = async (eventId: string, operations: unknown[]) => { await e.submit({ eventId, actorId: 'a', transactionId: eventId, branchId: 'main', baseRevision: e.state.revision, scopeId: 'page', operations }); w.renderer.apply(e.state); };
    await edit('label', [{ op: 'insert', parentId: 'sidebar', beforeId: null, node: { id: 'label', type: 'Label', props: { text: 'Search label', forId: 'search' }, children: [] } }]);
    await e.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: e.state.revision, label: 'C', parentCheckpointId: null, capture: null });
    await edit('change', [{ op: 'insert', parentId: 'page', beforeId: null, node: { id: 'other', type: 'TextField', props: {}, children: [] } }, { op: 'setProps', nodeId: 'label', set: { forId: 'other' }, unset: [] }]);
    w.labelBefore = (document.querySelector('label') as HTMLLabelElement).control?.id;
    const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: e.state.revision, expectedScopeHash: w.hashScope(e.state, 'sidebar'), statePolicy: 'preserve-compatible', insertion: null };
    const plan = await e.previewRestore(request); await e.submit({ kind: 'restore.apply', request, planHash: plan.planHash }); w.renderer.apply(e.state, e.restorePresentation('restore'));
  });
  expect(await page.evaluate(() => (window as any).labelBefore)).toBe('canvas-node-other');
  expect(await page.locator('label').evaluate((label: HTMLLabelElement) => label.control?.id)).toBe('canvas-node-search');
  await page.locator('label').click(); await expect(page.locator('[data-node-id=search]')).toBeFocused();
});
test('production catch-up drains multiple committed updates after IME ends', async ({ page }) => {
  await boot(page);
  const revision = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
  await apply(page, { eventId: 'seed', actorId: 'a', transactionId: 'seed', branchId: 'main', baseRevision: revision, scopeId: 'root', operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id: 'search', type: 'TextField', props: { value: 'initial' }, children: [] } }] });
  const input = page.frameLocator('iframe').locator('[data-node-id=search]'); await input.fill('composing');
  await input.evaluate(e => e.dispatchEvent(new CompositionEvent('compositionstart')));
  for (const value of ['first committed', 'latest committed']) {
    const info = await apply(page, { kind: 'scope.inspect', scopeId: 'root' });
    const ack = await apply(page, { eventId: value, actorId: 'a', transactionId: value, branchId: info.branchId, baseRevision: info.revision, scopeId: 'root', operations: [{ op: 'setProps', nodeId: 'search', set: { value }, unset: [] }] });
    expect(ack.rendered.deferred).toBe(true); await expect(input).toHaveValue('composing');
  }
  await input.evaluate(e => e.dispatchEvent(new CompositionEvent('compositionend')));
  await expect(input).toHaveValue('latest committed');
  expect(await page.evaluate(() => (window as any).testHost.bundle.lastSeq)).toBe(3);
});

test('R4 production shell stale batch preserves typing after composition drains', async ({ page }) => {
  await boot(page);
  const revision = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
  await apply(page, { eventId: 'seed', actorId: 'a', transactionId: 'seed', branchId: 'main', baseRevision: revision, scopeId: 'root', operations: [{ op: 'insert', parentId: 'root', beforeId: null, node: { id: 'search', type: 'TextField', props: { value: 'initial' }, children: [] } }] });
  const input = page.frameLocator('iframe').locator('[data-node-id=search]'); await input.fill('composing');
  await input.evaluate(e => e.dispatchEvent(new CompositionEvent('compositionstart')));
  let command: unknown;
  for (const value of ['first committed', 'latest committed']) {
    const info = await apply(page, { kind: 'scope.inspect', scopeId: 'root' });
    command = { eventId: value, actorId: 'a', transactionId: value, branchId: info.branchId, baseRevision: info.revision, scopeId: 'root', operations: [{ op: 'setProps', nodeId: 'search', set: { value }, unset: [] }] };
    expect((await apply(page, command)).rendered.deferred).toBe(true);
  }
  // Production posts the revision reply before this later listener completes IME.
  await input.evaluate(e => {
    const trace: string[] = []; (window as any).r4Trace = trace;
    const listener = (event: MessageEvent) => {
      if (event.data?.kind !== 'revision' || event.data?.channel !== 'canvas-preview-1') return;
      window.removeEventListener('message', listener);
      e.dispatchEvent(new CompositionEvent('compositionend'));
      queueMicrotask(() => {
        trace.push((e as HTMLInputElement).value);
        (e as HTMLInputElement).value = 'new local input after IME';
        e.dispatchEvent(new Event('input', { bubbles: true }));
        trace.push((e as HTMLInputElement).value);
      });
    };
    window.addEventListener('message', listener);
  });
  const retry = await apply(page, command);
  expect(await input.evaluate(() => (window as any).r4Trace)).toEqual(['latest committed', 'new local input after IME']);
  expect(retry.duplicate).toBe(true);
  expect(retry.rendered.resets).toEqual([]);
  await expect(input).toHaveValue('new local input after IME');
  expect(await page.evaluate(() => (window as any).testHost.bundle.lastSeq)).toBe(3);
  expect(await page.evaluate(() => (window as any).testHost.receipts.size)).toBe(0);
});

// Ruling 2: history's own before/source captures are bookkeeping. The shell commands native and the page call refuse them.
test('production shell: a history capture ID is refused by checkpoint.inspect, checkpoint.export and restore.preview, and never listed', async ({ page }) => {
  await boot(page);
  const revision = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.revision);
  await apply(page, { eventId: 'seed', actorId: 'a', transactionId: 'seed', branchId: 'main', baseRevision: revision, scopeId: 'root', operations: [
    { op: 'insert', parentId: 'root', beforeId: null, node: { id: 'sidebar', type: 'VStack', props: {}, children: [] } }] });
  const c1 = await apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
  await apply(page, { kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: c1.revision, label: 'C1', parentCheckpointId: null, capture: null });
  const info = await apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
  await apply(page, { eventId: 'edit', actorId: 'a', transactionId: 'edit', branchId: info.branchId, baseRevision: info.revision, scopeId: 'sidebar', operations: [{ op: 'setProps', nodeId: 'sidebar', set: { gap: 4 }, unset: [] }] });
  const scope = await apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
  const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: scope.revision, expectedScopeHash: scope.scopeHash, statePolicy: 'preserve-compatible', insertion: null };
  const preview = await apply(page, { kind: 'restore.preview', request });
  expect((await apply(page, { kind: 'restore.apply', request, planHash: preview.plan.planHash })).refusal).toBeUndefined();
  const capture = `history-${hashJson({ eventId: 'restore', purpose: 'Before restore' })}`;
  const now = await apply(page, { kind: 'scope.inspect', scopeId: 'sidebar' });
  for (const command of [{ kind: 'checkpoint.inspect', checkpointId: capture }, { kind: 'checkpoint.export', checkpointId: capture },
    { kind: 'restore.preview', request: { ...request, eventId: 'peek', checkpointId: capture, expectedRevision: now.revision, expectedScopeHash: now.scopeHash } }])
    expect((await apply(page, command)).refusal?.code, JSON.stringify(command.kind)).toBe('checkpoint_internal');
  expect(JSON.stringify(await apply(page, { kind: 'checkpoint.list' }))).not.toContain(capture);
  expect((await apply(page, { kind: 'checkpoint.inspect', checkpointId: 'C1' })).refusal).toBeUndefined();   // a user checkpoint is unaffected
});
