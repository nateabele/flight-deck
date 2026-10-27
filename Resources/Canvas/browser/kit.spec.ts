import { test, expect } from '@playwright/test';
import { kitFixture } from '../test/fixtures/kit.ts';
test.beforeEach(async ({ page }) => { await page.goto('/'); await page.evaluate(state => { const w = window as any; w.state = state; w.renderer.apply(state); }, kitFixture()); });
test('complete gallery has stable, semantic controls, rows, cells and accessible labels', async ({ page }) => {
  for (const [id, tag] of Object.entries({ save: 'BUTTON', TextField: 'INPUT', SearchField: 'INPUT', SecureField: 'INPUT', TextEditor: 'TEXTAREA', Checkbox: 'INPUT', Toggle: 'INPUT', Slider: 'INPUT', Stepper: 'INPUT', ProgressView: 'PROGRESS', popup: 'SELECT', table: 'TABLE', 'table-row': 'TR', 'cell-status': 'TD' })) {
    expect(await page.locator(`[data-node-id="${id}"]`).evaluate(e => e.tagName)).toBe(tag);
  }
  await expect(page.locator('[data-node-id="SecureField"]')).toHaveAttribute('type', 'password');
  await expect(page.locator('[data-node-id="segments"]')).toHaveAttribute('role', 'radiogroup');
  await expect(page.locator('[data-node-id="sheet"]')).toHaveAttribute('role', 'dialog');
});
test('local bindings and actions read current metadata after same-ID patches and attach once', async ({ page }) => {
  const result = await page.evaluate(() => {
    const w = window as any, events: any[] = []; w.renderer.onInteraction = (e: any) => events.push(e);
    const button = document.querySelector('[data-node-id="save"]') as HTMLButtonElement;
    button.click();
    for (let i = 0; i < 5; i++) { w.state.nodes.save.props.action = 'new-save'; w.renderer.apply(w.state); }
    button.click();
    w.state.nodes.TextField.props = { bindingId: 'new-binding', serializerVersion: 2, captureValue: true, action: 'edit' }; w.renderer.apply(w.state);
    const current = document.querySelector('[data-node-id="TextField"]') as HTMLInputElement; current.value = 'draft'; current.dispatchEvent(new Event('input'));
    w.state.nodes.TextField.props.captureValue = false; w.state.nodes.TextField.props.action = 'private-edit'; w.renderer.apply(w.state); document.querySelector('[data-node-id="TextField"]')!.dispatchEvent(new Event('input'));
    return events;
  });
  expect(result.map((e: any) => e.action)).toEqual(['save', 'new-save', 'edit', 'private-edit']);
  expect(result[2]).toMatchObject({ bindingId: 'new-binding', serializerVersion: 2, value: 'draft' });
  expect(result[3]).not.toHaveProperty('value');
});
test('keyboard selection, dirty segments/list/table values and Escape survive patches', async ({ page }) => {
  const segment = page.locator('[data-node-id="segment-one"]'); await segment.focus(); await page.keyboard.press('ArrowRight');
  await expect(page.locator('[data-node-id="segment-two"]')).toHaveAttribute('aria-checked', 'true');
  await page.locator('[data-node-id="row-advanced"]').click();
  await page.evaluate(() => { const w = window as any; w.state.nodes.caption.props.text = 'patched'; w.renderer.apply(w.state); });
  await expect(page.locator('[data-node-id="segment-two"]')).toHaveAttribute('aria-checked', 'true');
  await expect(page.locator('[data-node-id="row-advanced"]')).toHaveAttribute('aria-selected', 'true');
  await page.locator('[data-node-id="sheet"]').focus(); await page.keyboard.press('Escape');
  await expect(page.locator('[data-node-id="sheet"]')).toBeHidden();
});
test('preview-only profiles, appearance, reduced preferences, enabled state and progress values apply', async ({ page }) => {
  const result = await page.evaluate(() => { const w = window as any; w.state.nodes.root.props = { appearance: 'dark', osProfile: 'macOS-26-v2', accent: '#af52de', reducedMotion: true, reducedTransparency: true, windowActive: false }; w.state.nodes.save.props.enabled = false; w.state.nodes.save.props.controlSize = 'small'; w.renderer.apply(w.state); const b = document.querySelector('[data-node-id="save"]')!; return { height: b.getBoundingClientRect().height, font: getComputedStyle(b).fontSize, progress: (document.querySelector('progress') as HTMLProgressElement).value }; });
  expect(result.height).toBe(20); expect(result.font).toBe('11px'); expect(result.progress).toBe(0.5);
  await expect(page.locator('[data-node-id="save"]')).toBeDisabled();
});
test('unsupported final style cannot leak earlier changes or discard a dirty field', async ({ page }) => {
  await page.locator('[data-node-id="TextField"]').fill('private');
  const result = await page.evaluate(() => { const w = window as any; const before = document.querySelector('main')!.innerHTML; w.state.nodes.save.props.title = 'leaked'; w.state.nodes.caption.props.style = 'mystery'; let error = ''; try { w.renderer.apply(w.state); } catch (e) { error = String(e); } return { error, same: before === document.querySelector('main')!.innerHTML }; });
  expect(result.error).toContain('unsupported_style'); expect(result.same).toBe(true); await expect(page.locator('[data-node-id="TextField"]')).toHaveValue('private');
});

test('checkbox, toggle, numeric, popup and radio controls support native keyboard paths', async ({ page }) => {
  for (const id of ['Checkbox', 'Toggle']) { const e = page.locator(`[data-node-id="${id}"]`); await e.focus(); await page.keyboard.press('Space'); await expect(e).toBeChecked(); }
  const slider = page.locator('[data-node-id="Slider"]'); await slider.focus(); await page.keyboard.press('ArrowRight'); await expect(slider).toHaveValue('0.6');
  const stepper = page.locator('[data-node-id="Stepper"]'); await stepper.focus(); await page.keyboard.press('ArrowUp'); await expect(stepper).toHaveValue('0.6');
  const popup = page.locator('[data-node-id="popup"]'); await popup.selectOption('two');
  await page.locator('[data-node-id="radio-one"]').focus(); await page.keyboard.press('ArrowDown');
  await expect(page.locator('[data-node-id="radio-two"]')).toHaveAttribute('aria-checked', 'true');
  await page.evaluate(() => { const w = window as any; w.state.nodes.caption.props.text = 'change'; w.renderer.apply(w.state); });
  await expect(stepper).toHaveValue('0.6'); await expect(slider).toHaveValue('0.6'); await expect(popup).toHaveValue('two');
});

test('private secure values cannot escape, action patches keep dirty inputs and removed choices diagnose resets', async ({ page }) => {
  const result = await page.evaluate(() => {
    const w = window as any, events: any[] = []; w.renderer.onInteraction = (e: any) => events.push(e);
    w.state.nodes.SecureField.props = { captureValue: true, bindingId: 'secret', action: 'secret-edit' };
    w.state.nodes.TextField.props = { captureValue: true, bindingId: 'name', action: 'old' }; w.renderer.apply(w.state);
    const secure = document.querySelector('[data-node-id="SecureField"]') as HTMLInputElement; secure.value = 'never-export'; secure.dispatchEvent(new Event('input'));
    const input = document.querySelector('[data-node-id="TextField"]') as HTMLInputElement; input.value = 'dirty'; input.dispatchEvent(new Event('input'));
    w.state.nodes.TextField.props.action = 'new'; w.renderer.apply(w.state); input.dispatchEvent(new Event('input'));
    const row = document.querySelector('[data-node-id="row-advanced"]') as HTMLElement; row.click(); w.state.nodes.list.children = ['row-general']; delete w.state.nodes['row-advanced']; w.state.tombstones.push('row-advanced'); const update = w.renderer.apply(w.state);
    return { events, same: input === document.querySelector('[data-node-id="TextField"]'), resets: update.resets };
  });
  expect(result.events[0]).not.toHaveProperty('value'); expect(result.events[2]).toMatchObject({ action: 'new', value: 'dirty' }); expect(result.same).toBe(true);
  expect(result.resets).toContainEqual({ nodeId: 'list', reason: 'selected option removed' });
});

test('explicit selection updates, default changes and removed appearance props clear stale state', async ({ page }) => {
  await page.locator('[data-node-id="segment-two"]').click();
  await page.evaluate(() => { const w = window as any; w.state.nodes.segments.props.value = 'two'; w.renderer.apply(w.state); w.state.nodes.segments.props.value = 'one'; w.state.nodes.root.props.appearance = 'dark'; w.state.nodes.save.props.width = 200; w.renderer.apply(w.state); delete w.state.nodes.save.props.width; delete w.state.nodes.root.props.appearance; w.renderer.apply(w.state); });
  await expect(page.locator('[data-node-id="segment-one"]')).toHaveAttribute('aria-checked', 'true');
  expect(await page.locator('[data-node-id="save"]').evaluate(e => (e as HTMLElement).style.width)).toBe('');
  await expect(page.locator('[data-node-id="root"]')).not.toHaveAttribute('data-kit-appearance', 'dark');
});

test('button actions work through keyed labels and radio groups have an initial keyboard entry', async ({ page }) => {
  const result = await page.evaluate(() => {
    const w = window as any, events: any[] = []; w.renderer.onInteraction = (e: any) => events.push(e);
    w.state.nodes.save.children = ['save-label']; w.state.nodes['save-label'] = { id: 'save-label', type: 'Text', props: { text: 'Save' }, children: [] };
    delete w.state.nodes.radios.props.value; w.renderer.apply(w.state);
    (document.querySelector('[data-node-id="save-label"]') as HTMLElement).click();
    const entry = [...document.querySelector('[data-node-id="radios"]')!.children].find(e => (e as HTMLElement).tabIndex === 0);
    return { events, entry: (entry as HTMLElement)?.dataset.nodeId };
  });
  expect(result.events).toHaveLength(1); expect(result.events[0].action).toBe('save'); expect(result.entry).toBe('radio-one');
});
