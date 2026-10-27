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
