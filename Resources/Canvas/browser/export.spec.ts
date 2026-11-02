import { test, expect } from '@playwright/test';
import { mkdtemp, mkdir, writeFile, readFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { kitFixture } from '../test/fixtures/kit.ts';
import { renderStaticPage } from '../src/renderer/static.ts';
import { openPinned, declaration, rootProps, checkpoint } from '../test/fixtures/comp.ts';

// The exported page is a serialization of the render plan the live renderer applies. Compare the two as DOM trees in a
// real browser, then open an exported folder from disk with scripts and network refused.
const normalize = `(function norm(el){
  const attrs = {}; for (const a of el.attributes) if (!['value','checked','disabled','readonly','placeholder','hidden','open','selected','style','srcdoc'].includes(a.name)) attrs[a.name] = a.value;
  const style = [...el.style].map(k => [k, el.style.getPropertyValue(k)]).sort((a, b) => a[0] < b[0] ? -1 : 1);
  const tag = el.tagName, form = ['INPUT','TEXTAREA','SELECT','OPTION'].includes(tag);
  const props = { value: form ? el.value : null, checked: tag === 'INPUT' ? el.checked : null, disabled: 'disabled' in el ? el.disabled : null, placeholder: form ? el.placeholder : null, hidden: el.hidden, open: tag === 'DETAILS' ? el.open : null, srcdoc: tag === 'IFRAME' ? el.getAttribute('srcdoc') : null };
  let children = tag === 'TEXTAREA' ? [] : [...el.childNodes].filter(n => !(n.nodeType === 3 && n.data === '')).map(n => n.nodeType === 3 ? n.data : norm(n));
  // An HTML parser puts rows of a table into a tbody; createElement does not. Same rows, same order, same styling.
  if (tag === 'TABLE' && children.length && children.every(c => c.tag === 'TR')) children = [{ tag: 'TBODY', attrs: {}, style: [], props: { value: null, checked: null, disabled: null, placeholder: null, hidden: false, open: null, srcdoc: null }, children }];
  return { tag, attrs, style, props, children };
})`;

test('static markup equals the live renderer DOM for the whole kit gallery', async ({ page }) => {
  await page.goto('/');
  const state = kitFixture();
  const html = renderStaticPage(state, { screenId: 'root', viewport: { id: 'default', width: 1000, height: 720 }, title: 'gallery', stylesheet: 'assets/kit.css' });
  const result = await page.evaluate(({ state, html, normalize }) => {
    const w = window as any, norm = eval(normalize);
    w.renderer.apply(state);
    const live = norm(document.querySelector('main > *')), parsed = new DOMParser().parseFromString(html, 'text/html');
    const exported = norm(parsed.body.firstElementChild);
    const diff = (a: any, b: any, path: string): string | null => {
      if (typeof a !== 'object' || a === null || typeof b !== 'object' || b === null) return JSON.stringify(a) === JSON.stringify(b) ? null : `${path}: live=${JSON.stringify(a)} exported=${JSON.stringify(b)}`;
      for (const key of new Set([...Object.keys(a), ...Object.keys(b)])) { const d = diff(a[key], b[key], `${path}/${a.tag ?? ''}${a.attrs?.['data-node-id'] ? '#' + a.attrs['data-node-id'] : ''}.${key}`); if (d) return d; }
      return null;
    };
    return { live, exported, first: diff(live, exported, ''), scripts: parsed.querySelectorAll('script').length };
  }, { state, html, normalize });
  expect(result.scripts).toBe(0);
  expect(result.first).toBeNull();
});

test('an exported folder opens from disk with the pinned kit applied, no script and no network', async ({ browser }, info) => {
  const { engine, host } = await openPinned();
  await engine.submit(rootProps(engine.state, declaration()));
  await checkpoint(engine, 'comp-r1');
  const out = await engine.exportCheckpoint('comp-r1');
  const dir = await mkdtemp(join(tmpdir(), 'fd-export-'));
  await mkdir(join(dir, 'assets'), { recursive: true });
  for (const { path, html } of out.html) await writeFile(join(dir, path), html);
  for (const asset of out.assets) await writeFile(join(dir, asset.path), await host.getBlob('canvas-a', asset.blobHash));
  await writeFile(join(dir, 'checkpoint.json'), out.checkpointJson);
  const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
  const page = await context.newPage();
  const requests: string[] = [];
  page.on('request', r => requests.push(r.url()));
  await page.goto('file://' + join(dir, out.entry));
  expect(await page.locator('script').count()).toBe(0);
  expect(await page.evaluate(() => [...document.styleSheets].filter(sheet => sheet.href?.endsWith('assets/kit.css')).length)).toBe(1);
  const button = page.locator('[data-node-id="home-go"]');
  await expect(button).toHaveText('Continue');
  // Only the pinned stylesheet gives a kit button its rounded, padded box.
  expect(await button.evaluate(e => getComputedStyle(e).borderTopLeftRadius)).not.toBe('0px');
  expect(await button.evaluate(e => e.getBoundingClientRect().height)).toBeGreaterThan(10);
  expect(await page.locator('body').evaluate(e => e.getBoundingClientRect().width)).toBe(390);
  expect(await page.locator('[data-node-id="settings-name"]').count()).toBe(0);
  // The policy refuses an injected script: nothing the page could be handed would run.
  await page.addScriptTag({ content: 'window.injected = true' }).catch(() => {});
  expect(await page.evaluate(() => (window as any).injected)).toBeUndefined();
  expect(requests.every(url => url.startsWith('file://'))).toBe(true);
  const meta = JSON.parse(await readFile(join(dir, 'checkpoint.json'), 'utf8'));
  await page.goto('file://' + join(dir, meta.pages['settings@phone']));
  await expect(page.locator('[data-node-id="settings-name"]')).toHaveValue('Ada');
  await page.screenshot({ path: info.outputPath('settings-phone.png') });
  await page.goto('file://' + join(dir, meta.pages['home@desktop']));
  expect(await page.locator('body').evaluate(e => e.getBoundingClientRect().width)).toBe(1000);
  await context.close();
});

test('a managed HTML node stays a sandboxed, script-less frame on the exported page', async ({ browser }) => {
  const { engine, host } = await openPinned();
  await engine.submit({ eventId: 'html', actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'html', operations: [
    { op: 'insert', parentId: 'home', beforeId: null, node: { id: 'legacy', type: 'ManagedHTML', props: { html: '<p id="legacy-text">Legacy screen</p><script>window.ran=true</script>', height: 120 }, children: [] } }] });
  await engine.submit(rootProps(engine.state, declaration()));
  await checkpoint(engine, 'comp-r1');
  const out = await engine.exportCheckpoint('comp-r1');
  const dir = await mkdtemp(join(tmpdir(), 'fd-export-'));
  await mkdir(join(dir, 'assets'), { recursive: true });
  for (const { path, html } of out.html) await writeFile(join(dir, path), html);
  for (const asset of out.assets) await writeFile(join(dir, asset.path), await host.getBlob('canvas-a', asset.blobHash));
  const page = await (await browser.newContext()).newPage();
  await page.goto('file://' + join(dir, out.entry));
  const frame = page.frames().find(f => f !== page.mainFrame())!;
  await expect(frame.locator('#legacy-text')).toHaveText('Legacy screen');
  expect(await frame.evaluate(() => (window as any).ran)).toBeUndefined();
  await expect(page.locator('iframe')).toHaveAttribute('sandbox', '');
  expect(await page.locator('script').count()).toBe(0);
});
