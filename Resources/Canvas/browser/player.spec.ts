import { test, expect } from '@playwright/test';
import type { Page } from '@playwright/test';
import { exportFlowComp, phoneRules, serve } from './player-fixture.ts';
import type { Exported } from './player-fixture.ts';

// The exported player in a real browser, served the way the phone serves it: its own policy as a response header and its
// document-start lockdown (no frame windows, workers or sockets) injected before the page's first script.
let exported: Exported, rules: Awaited<ReturnType<typeof phoneRules>>;
test.beforeAll(async () => { exported = await exportFlowComp(); rules = await phoneRules(); });
async function open(page: Page, query = '', hash = '') {
  const server = await serve(exported, rules.csp);
  await page.addInitScript({ content: rules.lockdown });
  const violations: string[] = [], errors: string[] = [];
  await page.exposeFunction('reportViolation', (text: string) => violations.push(text));
  await page.addInitScript({ content: `document.addEventListener('securitypolicyviolation', e => window.reportViolation(e.violatedDirective + ' ' + e.blockedURI));` });
  page.on('pageerror', e => errors.push(String(e))); page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
  await page.goto(`${server.origin}/player.html${query}${hash}`);
  return { server, violations, errors };
}
const shown = (page: Page, id: string) => expect(page.locator(`[data-node-id="${id}"]`)).toBeVisible();
const gone = (page: Page, id: string) => expect(page.locator(`[data-node-id="${id}"]`)).toBeHidden();

test('the entry screen shows first; #<screen> selects a screen, hashchange follows, an unknown screen is the entry screen', async ({ page }) => {
  const { server } = await open(page);
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'home');
  await shown(page, 'home-go'); await gone(page, 'settings-name'); await gone(page, 'about-back');
  await page.evaluate(() => { location.hash = '#settings'; });
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'settings');
  await shown(page, 'settings-name'); await gone(page, 'home-go');
  await page.evaluate(() => { location.hash = '#about'; });
  await shown(page, 'about-back'); await gone(page, 'settings-name');
  await page.evaluate(() => { location.hash = '#does-not-exist'; });
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'home'); await shown(page, 'home-go');
  await page.goBack();
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'about');
  await server.close();
});

test('a deep link opens straight on its screen, and the title names it', async ({ page }) => {
  const { server } = await open(page, '', '#settings');
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'settings');
  await expect(page).toHaveTitle('Settings (phone)');
  await server.close();
});

test('?size selects the viewport; the first (default) viewport is used when it is missing or unknown', async ({ page }) => {
  const { server } = await open(page);
  const width = () => page.locator('body').evaluate(e => e.getBoundingClientRect().width);
  expect(await width()).toBe(390);
  await page.goto(`${server.origin}/player.html?size=desktop#settings`);
  expect(await width()).toBe(1000);
  await expect(page.locator('body')).toHaveAttribute('data-fd-viewport', 'desktop');
  await expect(page.locator('meta[name=viewport]')).toHaveAttribute('content', 'width=1000, initial-scale=1');
  await page.goto(`${server.origin}/player.html?size=nope`);
  expect(await width()).toBe(390);
  await server.close();
});

test('every flow in document.json works by clicking its control; a disabled control does nothing', async ({ page }) => {
  const { server } = await open(page);
  const doc = JSON.parse(exported.files.get('document.json') as string);
  expect(doc.flows).toEqual([{ from: 'home-go', to: 'settings' }, { from: 'home-row', to: 'about' }, { from: 'home-off', to: 'about' }, { from: 'settings-back', to: 'home' }, { from: 'about-back', to: 'home' }].sort((a, b) => doc.flows.findIndex((f: typeof a) => f.from === a.from) - doc.flows.findIndex((f: typeof a) => f.from === b.from)));
  for (const { from, to } of doc.flows) {
    if (from === 'home-off') continue;
    await page.evaluate(({ from }) => { const screen = ({ 'home-go': 'home', 'home-row': 'home', 'settings-back': 'settings', 'about-back': 'about' } as Record<string, string>)[from]; location.hash = '#' + screen; }, { from });
    await shown(page, from);
    await page.locator(`[data-node-id="${from}"]`).click();
    await expect(page.locator('body')).toHaveAttribute('data-fd-screen', to);
    expect(new URL(page.url()).hash).toBe('#' + to);
  }
  await page.evaluate(() => { location.hash = '#home'; });
  await page.locator('[data-node-id="home-off"]').click({ force: true });
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'home');
  await server.close();
});

test('a focused list row follows its flow with the keyboard', async ({ page }) => {
  const { server } = await open(page);
  await page.locator('[data-node-id="home-row"]').focus();
  await page.keyboard.press('Enter');
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'about');
  await server.close();
});

test('inputs are live and seeded from the captured values, change only on the page, and a reload resets them', async ({ page }) => {
  const { server } = await open(page, '', '#settings');
  const name = page.locator('[data-node-id="settings-name"]');
  await expect(name).toHaveValue('Grace');
  await name.fill('Hopper');
  await page.evaluate(() => { location.hash = '#home'; });
  await page.locator('[data-node-id="home-check"]').check(); await page.locator('[data-node-id="home-name"]').fill('a@b.c');
  await page.evaluate(() => { location.hash = '#settings'; });
  await expect(name).toHaveValue('Hopper');
  expect(await page.evaluate(() => ({ local: localStorage.length, session: sessionStorage.length, cookie: document.cookie }))).toEqual({ local: 0, session: 0, cookie: '' });
  await page.reload();
  await expect(name).toHaveValue('Grace');
  await page.evaluate(() => { location.hash = '#home'; });
  await expect(page.locator('[data-node-id="home-check"]')).not.toBeChecked(); await expect(page.locator('[data-node-id="home-name"]')).toHaveValue('');
  expect(server.requests.every(r => r.method === 'GET')).toBe(true);
  await server.close();
});

// Everything frame-like in a document: the one shape the player may emit is <iframe sandbox="" srcdoc="…"> and nothing else.
export const frameShapeViolations = () => {
  const bad: string[] = [];
  for (const e of document.querySelectorAll('object, embed, frame, frameset, applet, portal, fencedframe')) bad.push(`<${e.tagName.toLowerCase()}>`);
  for (const f of document.querySelectorAll('iframe')) {
    const names = f.getAttributeNames();
    if (f.getAttribute('sandbox') !== '') bad.push(`iframe sandbox=${JSON.stringify(f.getAttribute('sandbox'))}`);
    if (!f.hasAttribute('srcdoc')) bad.push('iframe without srcdoc');
    for (const name of ['src', 'allow', 'allowfullscreen', 'allowpaymentrequest', 'name', 'csp']) if (names.includes(name)) bad.push(`iframe ${name}`);
  }
  return bad;
};
test('the only frame the player emits is <iframe sandbox="" srcdoc>, on every screen', async ({ page }) => {
  const { server } = await open(page);
  for (const screen of ['home', 'settings', 'about']) {
    await page.evaluate(screen => { location.hash = '#' + screen; }, screen);
    expect(await page.evaluate(frameShapeViolations)).toEqual([]);
  }
  expect(await page.locator('iframe').count()).toBe(1);
  expect(await page.locator('iframe').getAttribute('sandbox')).toBe('');
  await server.close();
});
test('the frame-shape scan fails on every other shape', async ({ page }) => {
  await page.setContent('<iframe src="x"></iframe><iframe sandbox="allow-scripts" srcdoc="x"></iframe><iframe sandbox srcdoc="x" allow="camera"></iframe><object data="x"></object><embed src="x"><iframe sandbox></iframe>');
  expect(await page.evaluate(frameShapeViolations)).toEqual(expect.arrayContaining(['<object>', '<embed>', 'iframe src', 'iframe without srcdoc', 'iframe sandbox="allow-scripts"', 'iframe allow']));
});

test("under the phone's own policy and lockdown the player starts, navigates, and trips no policy, eval or network rule", async ({ page }) => {
  const { server, violations, errors } = await open(page);
  await page.locator('[data-node-id="home-go"]').click();
  await expect(page.locator('body')).toHaveAttribute('data-fd-screen', 'settings');
  expect(await page.evaluate(() => [typeof Worker, typeof WebSocket, typeof RTCPeerConnection])).toEqual(['undefined', 'undefined', 'undefined']);
  expect(await page.evaluate(() => { const f = document.createElement('iframe'); return f.contentWindow === undefined; })).toBe(true);
  expect(violations).toEqual([]); expect(errors).toEqual([]);
  expect([...new Set(server.requests.map(r => r.path))].sort()).toEqual(['assets/kit.css', 'player.html', 'player.js']);
  await server.close();
});

test('with no eval permitted anywhere, the player draws the whole comp (zod runs on its interpreter)', async ({ page }) => {
  const { server, violations, errors } = await open(page, '?size=desktop');
  await shown(page, 'home-go');
  expect(violations.filter(v => /eval|script-src/.test(v))).toEqual([]); expect(errors).toEqual([]);
  await server.close();
});
