import { test, expect } from '@playwright/test';
import { kitFixture } from '../test/fixtures/kit.ts';

test.beforeEach(async ({ page }) => {
  await page.goto('/');
  await page.evaluate(state => { const w = window as any; w.state = state; w.renderer.apply(state); }, kitFixture());
});

test('R1 overflowing derived progress refuses validate/apply before touching any DOM or dirty state', async ({ page }) => {
  await page.locator('[data-node-id="TextField"]').fill('private');
  const result = await page.evaluate(() => {
    const w = window as any, before = document.querySelector('main')!.innerHTML;
    w.state.nodes.save.props.title = 'Leaked';
    w.state.nodes.ProgressView.props = { min: -1e308, max: 1e308, value: 0 };
    const errors: string[] = [];
    for (const method of ['validate', 'apply']) { try { w.renderer[method](w.state); errors.push('accepted'); } catch (e) { errors.push(String(e)); } }
    return { errors, same: before === document.querySelector('main')!.innerHTML };
  });
  expect(result.errors.every(error => error.includes('invalid_prop'))).toBe(true);
  expect(result.same).toBe(true);
  await expect(page.locator('[data-node-id="TextField"]')).toHaveValue('private');
});

for (const parent of ['row-general', 'cell-name']) test(`R2 ${parent} embedded editor keeps editing keys and already-handled group keys`, async ({ page }) => {
  await page.evaluate(parent => {
    const w = window as any; w.state.nodes[parent].children = ['nested-editor'];
    w.state.nodes['nested-editor'] = { id: 'nested-editor', type: 'TextField', props: { defaultValue: 'abcdef' }, children: [] };
    w.renderer.apply(w.state);
  }, parent);
  const input = page.locator('[data-node-id="nested-editor"]'); await input.focus();
  const result = await input.evaluate((e: HTMLInputElement) => {
    e.setSelectionRange(2, 2);
    return ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End'].map(key => {
      const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }); e.dispatchEvent(event);
      return { key, prevented: event.defaultPrevented, focused: document.activeElement === e };
    });
  });
  expect(result.every(row => !row.prevented && row.focused)).toBe(true);
  const handled = await page.evaluate(() => {
    const row = document.querySelector<HTMLElement>('[data-node-id="row-general"]')!; row.focus();
    row.addEventListener('keydown', e => e.preventDefault(), { once: true });
    row.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', bubbles: true, cancelable: true }));
    return document.activeElement === row;
  });
  expect(handled).toBe(true);
});

for (const change of ['max', 'min', 'step', 'maxLength']) test(`R3 changed ${change} resets incompatible dirty state with a diagnostic`, async ({ page }) => {
  const result = await page.evaluate(change => {
    const w = window as any;
    w.state.nodes.Stepper.props = { min: 0, max: 10, step: change === 'min' ? 0.5 : 1, value: change === 'min' ? 10 : 0 };
    w.state.nodes.Slider.props = { min: 0, max: 10, step: change === 'min' ? 0.5 : 1, value: change === 'min' ? 10 : 0 };
    w.state.nodes.TextField.props = { defaultValue: 'seed', maxLength: 20 };
    w.renderer.apply(w.state);
    for (const id of ['Stepper', 'Slider', 'TextField']) {
      const e = document.querySelector<HTMLInputElement>(`[data-node-id="${id}"]`)!; e.value = id === 'TextField' ? 'private long draft' : change === 'step' ? '3' : '9'; e.dispatchEvent(new Event('input'));
    }
    if (change === 'maxLength') w.state.nodes.TextField.props.maxLength = 3;
    else for (const id of ['Stepper', 'Slider']) {
      if (change === 'min') { w.state.nodes[id].props.min = 9.5; }
      else w.state.nodes[id].props[change] = 2;
    }
    const result = w.renderer.apply(w.state);
    return { resets: result.resets, values: ['Stepper', 'Slider', 'TextField'].map(id => (document.querySelector(`[data-node-id="${id}"]`) as HTMLInputElement).value) };
  }, change);
  const ids = change === 'maxLength' ? ['TextField'] : ['Stepper', 'Slider'];
  for (const nodeId of ids) expect(result.resets).toContainEqual({ nodeId, reason: 'constraints changed: incompatible dirty value' });
  expect(result.values).toEqual(change === 'maxLength' ? ['9', '9', 'see'] : change === 'min' ? ['10', '10', 'private long draft'] : ['0', '0', 'private long draft']);
});

test('R4 nested light/dark/system scopes override tokens and patch without replacing the field', async ({ page }) => {
  await page.emulateMedia({ colorScheme: 'dark' });
  const result = await page.evaluate(() => {
    const w = window as any, colors: string[] = [];
    const field = document.querySelector('[data-node-id="TextField"]')!;
    for (const appearance of ['dark', 'light', 'system', 'dark']) {
      w.state.nodes.form.props.appearance = appearance; w.renderer.apply(w.state); colors.push(getComputedStyle(field).backgroundColor);
    }
    return { colors, same: field === document.querySelector('[data-node-id="TextField"]') };
  });
  expect(result.colors).toEqual(['rgb(30, 30, 30)', 'rgb(255, 255, 255)', 'rgb(30, 30, 30)', 'rgb(30, 30, 30)']);
  expect(result.same).toBe(true);
});

test('R5 NavigationSplitView keeps keyed panes and dirty detail edits across column-visibility patches', async ({ page }) => {
  await page.evaluate(() => {
    const w = window as any; w.state.nodes.body.type = 'NavigationSplitView'; w.renderer.apply(w.state);
  });
  await page.locator('[data-node-id="TextField"]').fill('detail draft');
  const result = await page.evaluate(() => {
    const w = window as any, field = document.querySelector('[data-node-id="TextField"]') as HTMLInputElement;
    field.focus(); field.setSelectionRange(1, 4);
    w.state.nodes.body.props.columnVisibility = 'detailOnly'; w.renderer.apply(w.state);
    const hidden = getComputedStyle(document.querySelector('[data-node-id="sidebar"]')!).display === 'none';
    w.state.nodes.body.props.columnVisibility = 'all'; w.renderer.apply(w.state);
    return { hidden, same: field === document.querySelector('[data-node-id="TextField"]'), value: field.value, focus: document.activeElement === field, selection: [field.selectionStart, field.selectionEnd], display: getComputedStyle(document.querySelector('[data-node-id="body"]')!).display };
  });
  expect(result).toEqual({ hidden: true, same: true, value: 'detail draft', focus: true, selection: [1, 4], display: 'flex' });
});

test('R6 slider paints local fill and profile/size thumbs through input and compatible patches', async ({ page }) => {
  const result = await page.evaluate(() => {
    const w = window as any, slider = document.querySelector('[data-node-id="Slider"]') as HTMLInputElement;
    slider.value = '0.8'; slider.dispatchEvent(new Event('input'));
    const before = slider.style.getPropertyValue('--kit-slider-ratio');
    w.state.nodes.caption.props.text = 'patch'; w.renderer.apply(w.state);
    const after = slider.style.getPropertyValue('--kit-slider-ratio');
    return { before, after, thumbWidth: getComputedStyle(slider).getPropertyValue('--kit-slider-thumb-width'), track: getComputedStyle(slider, '::-webkit-slider-runnable-track').backgroundImage };
  });
  expect(result.before).toBe('0.8'); expect(result.after).toBe('0.8'); expect(Number.parseFloat(result.thumbWidth)).toBeGreaterThan(12);
  await page.locator('[data-node-id="Slider"]').focus(); await page.keyboard.press('ArrowRight');
  expect(await page.locator('[data-node-id="Slider"]').evaluate(e => (e as HTMLElement).style.getPropertyValue('--kit-slider-ratio'))).toBe('0.9');
});

test('R7 explicit authored disclosure changes override local expansion but unrelated patches preserve it', async ({ page }) => {
  const result = await page.evaluate(() => {
    const w = window as any;
    w.state.nodes.root.children.push('details'); w.state.nodes.details = { id: 'details', type: 'DisclosureGroup', props: { expanded: false }, children: ['summary'] }; w.state.nodes.summary = { id: 'summary', type: 'Summary', props: { text: 'Details' }, children: [] }; w.renderer.apply(w.state);
    const details = document.querySelector('details')!;
    w.state.nodes.details.props.expanded = true; const first = w.renderer.apply(w.state); const opened = details.open;
    details.open = false; w.state.nodes.caption.props.text = 'unrelated'; w.renderer.apply(w.state); const preserved = !details.open;
    w.state.nodes.details.props.expanded = false; w.renderer.apply(w.state); details.open = true;
    w.state.nodes.details.props.expanded = true; w.renderer.apply(w.state);
    w.state.nodes.details.props.expanded = false; const last = w.renderer.apply(w.state);
    return { opened, preserved, closed: !details.open, resets: [...first.resets, ...last.resets] };
  });
  expect(result.opened).toBe(true); expect(result.preserved).toBe(true); expect(result.closed).toBe(true);
  expect(result.resets).toContainEqual({ nodeId: 'details', reason: 'explicit reset' });
});

test('R3 compatible dirty values survive changed constraints without a reset', async ({ page }) => {
  const result = await page.evaluate(() => {
    const w = window as any; w.state.nodes.Stepper.props = { value: 0, min: 0, max: 10, step: 1 }; w.renderer.apply(w.state);
    const input = document.querySelector('[data-node-id="Stepper"]') as HTMLInputElement; input.value = '2'; input.dispatchEvent(new Event('input'));
    w.state.nodes.Stepper.props.max = 4; w.state.nodes.Stepper.props.step = 2; const result = w.renderer.apply(w.state);
    return { value: input.value, resets: result.resets };
  });
  expect(result).toEqual({ value: '2', resets: [] });
});
