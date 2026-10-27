import { test, expect } from '@playwright/test';
test.beforeEach(async ({ page }) => { await page.goto('/'); await page.evaluate(() => { const w = window as any; w.state = w.fixture(); w.renderer.apply(w.state); }); });
test('keyed patches preserve dirty values, focus, caret, literal text and moved identity', async ({ page }) => {
  const input = page.locator('[data-node-id="search"]'); await input.fill('unsent $&'); await input.focus();
  await input.evaluate((e: HTMLInputElement) => e.setSelectionRange(1, 6, 'backward'));
  await page.evaluate(() => { const w = window as any; w.original = document.querySelector('[data-node-id="search"]'); w.state.nodes.sidebar.props.width=240; w.state.nodes.search.props.defaultValue='new default'; w.state.nodes.main.props.text='$& <script>literal</script>'; w.renderer.apply(w.state); });
  await expect(input).toHaveValue('unsent $&'); await expect(input).toBeFocused();
  expect(await input.evaluate((e: HTMLInputElement) => [e.selectionStart,e.selectionEnd,e.selectionDirection])).toEqual([1,6,'backward']);
  expect(await page.evaluate(() => (window as any).original === document.querySelector('[data-node-id="search"]'))).toBe(true);
  await expect(page.locator('[data-node-id="main"]')).toHaveText('$& <script>literal</script>');
  await expect(page.locator('script')).toHaveCount(1);
});
test('explicit reset and type/binding/serializer changes report discarded state', async ({ page }) => {
  const input = page.locator('[data-node-id="search"]'); await input.fill('dirty');
  await page.evaluate(() => { const w=window as any; w.state.nodes.search.props={ defaultValue:'reset', valueReset:1 }; w.result=w.renderer.apply(w.state); });
  await expect(input).toHaveValue('reset');
  expect(await page.evaluate(() => (window as any).result.resets)).toEqual([{nodeId:'search',reason:'explicit reset'}]);
  for (const props of [{bindingId:'b'}, {bindingId:'b',serializerVersion:2}, {bindingId:'b',serializerVersion:2,inputType:'email'}]) {
    await input.fill('dirty');
    await page.evaluate(p => {const w=window as any; w.state.nodes.search.props=p; w.result=w.renderer.apply(w.state);}, props);
    await expect(input).toHaveValue('');
    expect(await page.evaluate(() => (window as any).result.resets[0].reason)).toContain('control/binding/serializer');
  }
});
test('invalid render retains whole last-good DOM and IME defers structural changes', async ({ page }) => {
  await page.locator('[data-node-id="search"]').fill('composing');
  await page.evaluate(() => { const w=window as any; w.element=document.querySelector('[data-node-id="search"]'); w.element.dispatchEvent(new CompositionEvent('compositionstart')); w.state.nodes.search.type='SecureField'; w.result=w.renderer.apply(w.state); });
  expect(await page.evaluate(() => (window as any).result.deferred)).toBe(true);
  expect(await page.locator('[data-node-id="search"]').evaluate((e:HTMLInputElement)=>e.type)).toBe('text');
  await page.evaluate(() => (window as any).element.dispatchEvent(new CompositionEvent('compositionend')));
  await expect(page.locator('[data-node-id="search"]')).toHaveAttribute('type','password');
  const before = await page.locator('main').innerHTML();
  await page.evaluate(() => { const w=window as any; w.state.nodes.main.type='rawHTML'; try {w.renderer.apply(w.state)} catch(e){w.error=String(e)} });
  expect(await page.locator('main').innerHTML()).toBe(before);
  expect(await page.evaluate(() => (window as any).error)).toContain('unsupported_component');
});
test('scroll, expansion, selection survive hidden patches and reattachment', async ({page}) => {
  await page.evaluate(() => { const w=window as any; w.state.nodes.sidebar.type='ScrollView'; w.state.nodes.sidebar.props={height:80}; w.state.nodes.search.props={height:400}; w.state.nodes.main={id:'main',type:'DisclosureGroup',props:{},children:['summary']}; w.state.nodes.summary={id:'summary',type:'Summary',props:{text:'Details'},children:[]}; w.renderer.apply(w.state); const scroll=document.querySelector('[data-node-id="sidebar"]')!; scroll.scrollTop=100; (document.querySelector('details') as HTMLDetailsElement).open=true; document.querySelector('main')!.style.visibility='hidden'; w.state.nodes.page.props.gap=30; w.renderer.apply(w.state); });
  expect(await page.locator('[data-node-id="sidebar"]').evaluate(e=>e.scrollTop)).toBe(100);
  expect(await page.locator('details').evaluate((e:HTMLDetailsElement)=>e.open)).toBe(true);
  await page.evaluate(()=>{const main=document.querySelector('main')!; main.remove(); document.body.prepend(main); main.style.visibility='visible';});
  expect(await page.locator('details').evaluate((e:HTMLDetailsElement)=>e.open)).toBe(true);
});
test('text selection and explicit authored values have distinct preservation rules', async ({ page }) => {
  await page.evaluate(() => {const w=window as any; const text=document.querySelector('[data-node-id="main"]')!.firstChild!; window.getSelection()!.setBaseAndExtent(text,0,text,3);w.state.nodes.sidebar.props.width=200;w.renderer.apply(w.state);});
  expect(await page.evaluate(()=>window.getSelection()!.toString())).toBe('Mai');
  const input=page.locator('[data-node-id="search"]');await input.fill('private draft');
  await page.evaluate(()=>{const w=window as any;w.state.nodes.search.props.value='explicit';w.result=w.renderer.apply(w.state);});
  await expect(input).toHaveValue('explicit');
  expect(await page.evaluate(()=>(window as any).result.resets[0].reason)).toBe('explicit reset');
});

const lateConversions = [
  ['Text', 'text'], ['Button', 'label'], ['TextField', 'defaultValue'],
  ['TextField', 'value'], ['TextField', 'placeholder'], ['Option', 'value'],
] as const;
for (const [type, prop] of lateConversions) {
  test(`late ${type}.${prop} refusal retains the whole DOM and interaction state`, async ({ page }) => {
    await page.evaluate(() => {
      const w = window as any;
      w.state.nodes.sidebar.type = 'ScrollView';
      w.state.nodes.sidebar.props = { height: 80 };
      w.state.nodes.search.props = { height: 400 };
      w.state.nodes.main = { id: 'main', type: 'Text', props: { text: 'last-good first' }, children: [] };
      w.state.nodes.page.children.push('details', 'last');
      w.state.nodes.details = { id: 'details', type: 'DisclosureGroup', props: {}, children: ['summary'] };
      w.state.nodes.summary = { id: 'summary', type: 'Summary', props: { text: 'Details' }, children: [] };
      w.state.nodes.last = { id: 'last', type: 'Text', props: { text: 'last-good last' }, children: [] };
      w.renderer.apply(w.state);
    });
    const input = page.locator('[data-node-id="search"]');
    await input.fill('unsent $&'); await input.focus();
    await input.evaluate((element: HTMLInputElement) => element.setSelectionRange(1, 6, 'backward'));
    const result = await page.evaluate(({ type, prop }) => {
      const w = window as any;
      const input = document.querySelector('[data-node-id="search"]') as HTMLInputElement;
      const scroll = document.querySelector('[data-node-id="sidebar"]') as HTMLElement;
      const details = document.querySelector('details')!;
      scroll.scrollTop = 100; details.open = true;
      const snapshot = () => ({
        html: document.querySelector('main')!.innerHTML,
        active: (document.activeElement as HTMLElement)?.dataset.nodeId,
        value: input.value, start: input.selectionStart, end: input.selectionEnd,
        direction: input.selectionDirection, scroll: scroll.scrollTop, expanded: details.open,
      });
      const before = snapshot();
      const candidate = structuredClone(w.state);
      candidate.nodes.sidebar.props.width = 240;
      candidate.nodes.search.props.defaultValue = 'candidate default';
      candidate.nodes.search.props.value = 'candidate reset';
      candidate.nodes.search.props.valueReset = 'candidate-reset';
      candidate.nodes.main.props.text = 'candidate leaked';
      candidate.nodes.last = { id: 'last', type, props: { [prop]: { toString: 'not callable', valueOf: 'not callable' } }, children: [] };
      let error = '';
      try { w.renderer.apply(candidate); } catch (e) { error = String(e); }
      const after = snapshot();
      // A refusal must leave the renderer's compatibility/dirty records intact too.
      w.state.nodes.search.props.defaultValue = 'later accepted default';
      w.renderer.apply(w.state);
      return { before, after, error, sameInput: input === document.querySelector('[data-node-id="search"]'), laterValue: input.value };
    }, { type, prop });
    expect(result.error).toContain('Cannot convert object to primitive value');
    expect(result.after).toEqual(result.before);
    expect(result.sameInput).toBe(true);
    expect(result.laterValue).toBe('unsent $&');
  });
}

test('Picker selects authored values after options mount and explicit updates override dirty selection', async ({ page }) => {
  const result = await page.evaluate(() => {
    const w = window as any;
    w.state.nodes.page.children.push('picker');
    w.state.nodes.picker = { id: 'picker', type: 'Picker', props: { value: 'b' }, children: ['a', 'b'] };
    w.state.nodes.a = { id: 'a', type: 'Option', props: { value: 'a', text: 'A' }, children: [] };
    w.state.nodes.b = { id: 'b', type: 'Option', props: { value: 'b', text: 'B' }, children: [] };
    w.renderer.apply(w.state);
    const picker = document.querySelector('select')!;
    const values = [picker.value];
    w.state.nodes.picker.children.push('c');
    w.state.nodes.c = { id: 'c', type: 'Option', props: { value: 'c', text: 'C' }, children: [] };
    w.state.nodes.picker.props.value = 'c';
    w.renderer.apply(w.state); values.push(picker.value);
    picker.value = 'a'; picker.dispatchEvent(new Event('change'));
    w.state.nodes.picker.props.value = 'b';
    const update = w.renderer.apply(w.state); values.push(picker.value);
    picker.value = 'c'; picker.dispatchEvent(new Event('change'));
    w.state.nodes.sidebar.props.width = 240;
    w.renderer.apply(w.state); values.push(picker.value);
    return { values, resets: update.resets, samePicker: picker === document.querySelector('select') };
  });
  expect(result.values).toEqual(['b', 'c', 'b', 'c']);
  expect(result.resets).toContainEqual({ nodeId: 'picker', reason: 'explicit reset' });
  expect(result.samePicker).toBe(true);
});

test('leaf labels and keyed children reconcile both ways without replacing sibling controls', async ({ page }) => {
  await page.evaluate(() => {
    const w = window as any;
    w.state.nodes.page.children.push('button');
    w.state.nodes.button = { id: 'button', type: 'Button', props: { text: 'Old label' }, children: [] };
    w.renderer.apply(w.state);
  });
  const input = page.locator('[data-node-id="search"]');
  await input.fill('unsent'); await input.focus();
  await input.evaluate((element: HTMLInputElement) => element.setSelectionRange(1, 4, 'backward'));
  const result = await page.evaluate(() => {
    const w = window as any;
    const input = document.querySelector('[data-node-id="search"]') as HTMLInputElement;
    const button = document.querySelector('button')!;
    w.state.nodes.button.children = ['label'];
    w.state.nodes.label = { id: 'label', type: 'Text', props: { text: 'New label' }, children: [] };
    w.renderer.apply(w.state);
    const labels = [button.textContent];
    w.state.nodes.button.children = []; w.state.nodes.button.props.text = 'Leaf again';
    delete w.state.nodes.label; w.state.tombstones.push('label');
    w.renderer.apply(w.state); labels.push(button.textContent);
    w.state.nodes.button.children = ['replacement'];
    w.state.nodes.replacement = { id: 'replacement', type: 'Text', props: { text: 'Child again' }, children: [] };
    w.renderer.apply(w.state); labels.push(button.textContent);
    return {
      labels, childNodes: button.childNodes.length,
      sameButton: button === document.querySelector('button'), sameInput: input === document.querySelector('[data-node-id="search"]'),
      value: input.value, focused: document.activeElement === input,
      selection: [input.selectionStart, input.selectionEnd, input.selectionDirection],
    };
  });
  expect(result.labels).toEqual(['New label', 'Leaf again', 'Child again']);
  expect(result.childNodes).toBe(1);
  expect(result.sameButton && result.sameInput && result.focused).toBe(true);
  expect(result.value).toBe('unsent');
  expect(result.selection).toEqual([1, 4, 'backward']);
});
