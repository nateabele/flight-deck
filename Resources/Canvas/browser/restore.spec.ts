import { test, expect } from '@playwright/test';
test.beforeEach(async ({ page }) => { await page.goto('/'); await page.evaluate(async () => { await (window as any).bootEngine(); }); });
test('committed scoped restore preserves dirty input/caret and current sibling, with C2 still restorable', async ({ page }) => {
  await page.evaluate(async () => {
    const w = window as any, e = w.engine;
    await e.submit({ kind: 'checkpoint.create', eventId: 'cp1', actorId: 'a', checkpointId: 'C1', scopeId: 'page', expectedRevision: e.state.revision, label: 'C1', parentCheckpointId: null, capture: null });
    await e.submit({ eventId: 'edit', actorId: 'a', transactionId: 'tx', scopeId: 'page', branchId: 'main', baseRevision: e.state.revision, operations: [
      { op: 'setProps', nodeId: 'sidebar', set: { width: 320 }, unset: [] }, { op: 'setProps', nodeId: 'search', set: { value: 'C2 default' }, unset: [] }, { op: 'text', nodeId: 'main', text: 'C2 main' }] });
    w.renderer.apply(e.state);
    await e.submit({ kind: 'checkpoint.create', eventId: 'cp2', actorId: 'a', checkpointId: 'C2', scopeId: 'sidebar', expectedRevision: e.state.revision, label: 'C2', parentCheckpointId: null, capture: null });
  });
  const input = page.locator('[data-node-id=search]'); await input.fill('unsent current'); await input.focus();
  await input.evaluate((e: HTMLInputElement) => e.setSelectionRange(2, 7, 'backward'));
  const result = await page.evaluate(async () => {
    const w = window as any, e = w.engine, original = document.querySelector('[data-node-id=search]');
    const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: e.state.revision, expectedScopeHash: w.hashScope(e.state, 'sidebar'), statePolicy: 'preserve-compatible', insertion: null };
    const plan = await e.previewRestore(request);
    await e.submit({ kind: 'restore.apply', request, planHash: plan.planHash });
    w.renderer.apply(e.state, e.restorePresentation('restore'));
    return { same: original === document.querySelector('[data-node-id=search]'), width: e.state.nodes.sidebar.props.width, checkpoints: e.checkpoints.map((c: any) => c.id) };
  });
  await expect(input).toHaveValue('unsent current'); await expect(input).toBeFocused();
  expect(await input.evaluate((e: HTMLInputElement) => [e.selectionStart, e.selectionEnd, e.selectionDirection])).toEqual([2, 7, 'backward']);
  await expect(page.locator('[data-node-id=main]')).toHaveText('C2 main');
  expect(result).toEqual({ same: true, width: 160, checkpoints: ['C1', 'C2'] });
});
test('explicit supported capture excludes private/secure fields; captured restore is opt-in', async ({ page }) => {
  const result = await page.evaluate(async () => {
    const w = window as any, e = w.engine;
    await e.submit({ eventId: 'capture-opt-in', actorId: 'a', transactionId: 'tx', scopeId: 'page', branchId: 'main', baseRevision: e.state.revision, operations: [
      { op: 'setProps', nodeId: 'search', set: { captureValue: true }, unset: [] },
      { op: 'insert', parentId: 'page', beforeId: null, node: { id: 'secret', type: 'SecureField', props: { captureValue: true }, children: [] } },
      { op: 'insert', parentId: 'page', beforeId: null, node: { id: 'private', type: 'TextField', props: {}, children: [] } }] });
    w.renderer.apply(e.state);
    for (const [id, value] of [['search', 'captured'], ['secret', 'secret-value'], ['private', 'private-value']]) { const el = document.querySelector('[data-node-id='+id+']') as HTMLInputElement; el.value = value; el.dispatchEvent(new Event('input')); }
    const snapshot = w.renderer.captureState(e.state.revision, 'page');
    await e.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: 'page', expectedRevision: e.state.revision, label: 'captured', parentCheckpointId: null, capture: 'supported' });
    (document.querySelector('[data-node-id=search]') as HTMLInputElement).value = 'current';
    const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: e.state.revision, expectedScopeHash: w.hashScope(e.state, 'sidebar'), statePolicy: 'restore-captured', insertion: null };
    const plan = await e.previewRestore(request); await e.submit({ kind: 'restore.apply', request, planHash: plan.planHash });
    w.renderer.apply(e.state, e.restorePresentation('restore'));
    return { snapshot, stored: [...w.host.blobs.values()].map((b: Uint8Array) => new TextDecoder().decode(b)).join('\n') };
  });
  expect(result.snapshot.controls).toHaveLength(1); expect(result.snapshot.controls[0].value).toBe('captured');
  expect(result.stored).not.toContain('secret-value'); expect(result.stored).not.toContain('private-value');
  await expect(page.locator('[data-node-id=search]')).toHaveValue('captured');
});
test('IME/refused preview never mislabels a capture as the latest authored revision', async ({ page }) => {
  const result = await page.evaluate(async () => {
    const w = window as any, e = w.engine, input = document.querySelector('[data-node-id=search]')!;
    input.dispatchEvent(new CompositionEvent('compositionstart'));
    await e.submit({ eventId: 'edit', actorId: 'a', transactionId: 'tx', scopeId: 'sidebar', branchId: 'main', baseRevision: e.state.revision, operations: [{ op: 'setProps', nodeId: 'search', set: { placeholder: 'new' }, unset: [] }] });
    const result = w.renderer.apply(e.state), seq = e.lastSeq, blobs = w.host.blobs.size;
    let error = ''; try { await e.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: 'page', expectedRevision: e.state.revision, label: 'wrong clock', parentCheckpointId: null, capture: 'supported' }); } catch (e) { error = String(e); }
    return { result, error, unchanged: e.lastSeq === seq && w.host.blobs.size === blobs };
  });
  expect(result.result.deferred).toBe(true); expect(result.error).toContain('revision'); expect(result.unchanged).toBe(true);
});
test('restore records actual incompatible dirty-state resets and invokes no control actions', async ({ page }) => {
  const result = await page.evaluate(async () => {
    const w = window as any, e = w.engine;
    const edit = async (id: string, props: object) => { await e.submit({ eventId: id, actorId: 'a', transactionId: id, scopeId: 'sidebar', branchId: 'main', baseRevision: e.state.revision, operations: [{ op: 'setProps', nodeId: 'search', set: props, unset: [] }] }); w.renderer.apply(e.state); };
    await edit('short', { maxLength: 3, defaultValue: 'old', action: 'save' });
    await e.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: e.state.revision, label: 'short', parentCheckpointId: null, capture: null });
    await edit('long', { maxLength: 20 });
    const input = document.querySelector('[data-node-id=search]') as HTMLInputElement;
    input.value = 'too long'; input.dispatchEvent(new Event('input'));
    let invoked = 0; w.renderer.onInteraction = () => invoked++;
    const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: e.state.revision, expectedScopeHash: w.hashScope(e.state, 'sidebar'), statePolicy: 'preserve-compatible', insertion: null };
    const plan = await e.previewRestore(request); await e.submit({ kind: 'restore.apply', request, planHash: plan.planHash });
    w.renderer.apply(e.state, e.restorePresentation('restore'));
    return { value: input.value, invoked, report: (w.host.bundle.events.at(-1).body as any).payload.plan.discardedState };
  });
  expect(result.value).toBe('old'); expect(result.invoked).toBe(0);
  expect(result.report).toContainEqual({ nodeId: 'search', reason: 'constraints changed: incompatible dirty value' });
});
test('process recovery restores only explicitly captured supported state and never resurrects deleted control state', async ({ page }) => {
  const result = await page.evaluate(async () => {
    const w = window as any, e = w.engine;
    await e.submit({ eventId: 'opt-in', actorId: 'a', transactionId: 'opt-in', scopeId: 'sidebar', branchId: 'main', baseRevision: e.state.revision, operations: [{ op: 'setProps', nodeId: 'search', set: { captureValue: true }, unset: [] }] });
    w.renderer.apply(e.state);
    const input = document.querySelector('[data-node-id=search]') as HTMLInputElement; input.value = 'saved draft'; input.dispatchEvent(new Event('input'));
    await e.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: e.state.revision, label: 'saved', parentCheckpointId: null, capture: 'supported' });
    await e.recover();
    const recovered = e.recoveredInteractions;
    input.value = '';
    for (const snapshot of recovered) w.renderer.restoreState(snapshot, e.state.rootId);
    const recoveredValue = input.value;
    await e.submit({ eventId: 'delete', actorId: 'a', transactionId: 'delete', scopeId: 'sidebar', branchId: 'main', baseRevision: e.state.revision, operations: [{ op: 'remove', nodeId: 'search' }] });
    w.renderer.apply(e.state);
    const request = { eventId: 'restore', actorId: 'a', checkpointId: 'C', scopeId: 'sidebar', expectedRevision: e.state.revision, expectedScopeHash: w.hashScope(e.state, 'sidebar'), statePolicy: 'preserve-compatible', insertion: null };
    const plan = await e.previewRestore(request); await e.submit({ kind: 'restore.apply', request, planHash: plan.planHash });
    w.renderer.apply(e.state, e.restorePresentation('restore'));
    await e.recover();
    return { recoveredValue, sourceRevision: recovered[0].revision, checkpointRevision: e.checkpoints[0].revision, remaining: e.recoveredInteractions };
  });
  expect(result.recoveredValue).toBe('saved draft'); expect(result.sourceRevision).toBe(result.checkpointRevision); expect(result.remaining).toEqual([]);
});
