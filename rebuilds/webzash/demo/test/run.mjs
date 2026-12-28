// run.mjs [old|new]: uses the page as a person would: in a sandboxed frame, with and without an
// origin of its own, and at phone width. Screenshots go to .work/shots/.
import { createRequire } from 'node:module';
import { mkdirSync } from 'node:fs';
import { serve } from './serve.mjs';
const { chromium } = createRequire('/opt/node-tools/node_modules/')('playwright');
const which = process.argv[2] || 'old', isNew = which === 'new';
mkdirSync('.work/shots', { recursive: true });
const server = await serve(0), port = server.address().port, browser = await chromium.launch();
let failed = 0; const ok = (what, yes, more = '') => { console.log((yes ? 'ok    ' : 'FAIL  ') + what + (yes ? '' : '  ' + more)); if (!yes) failed++; };
for (const [mode, q, vp] of [['with an origin', '', { width: 1100, height: 900 }], ['without an origin', '&opaque=1', { width: 390, height: 844 }]]) {
  console.log('--', mode, vp.width);
  const page = await browser.newPage({ viewport: vp }), errors = [];
  page.on('pageerror', e => errors.push(e.message));
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text().slice(0, 300)); });
  const t0 = Date.now();
  await page.goto(`http://127.0.0.1:${port}/outer?only=${which}${q}`);
  await page.waitForTimeout(300);
  const host = page.frames().find(f => f.url().includes('index.html'));
  const app = page.frameLocator('iframe').locator('#' + which), prog = app.frameLocator('iframe').last();
  const at = async re => { for (let i = 0; i < 100; i++) { const v = await app.locator('input').first().inputValue().catch(() => ''); const n = await app.locator('iframe').count(), b = await app.locator('.busy').isVisible(); if (re.test(v) && n === 1 && !b) return v; await page.waitForTimeout(100); } return 'still at ' + await app.locator('input').first().inputValue(); };
  const go = p => host.evaluate(([w, p]) => apps[w].go(p).then(r => r.status), [which, p]);
  try {
    await host.evaluate(w => apps[w].ready.then(() => 1), which);
    ok(`starts signed in (${Date.now() - t0} ms)`, /dashboard/.test(await at(/dashboard/)));
    await prog.getByText('Acme & Co').first().waitFor({ timeout: 5000 });
    await page.screenshot({ path: `.work/shots/${which}-${vp.width}-dashboard.png` });
    if (vp.width < 600) await prog.locator('button.navbar-toggle, .menu-button, [data-bs-toggle=collapse], .menu-toggle').first().click();
    await prog.getByRole('link', { name: 'Accounts', exact: true }).first().click();
    ok('a link in the menu opens the accounts', /accounts\/show/.test(await at(/accounts\/show/)));
    await prog.getByText('First National Bank').first().waitFor();
    await page.screenshot({ path: `.work/shots/${which}-${vp.width}-accounts.png` });
    await app.getByRole('button', { name: 'Back' }).click();
    ok('back returns', /dashboard/.test(await at(/dashboard/)));

    await go('/entries/add/receipt'); await at(/entries\/add/);
    const rows = prog.locator('tr:has(select[name*="[ledger_id]"])'), n = await rows.count();
    await prog.locator('.addrow, [data-add-line]').first().click();
    await rows.nth(n).waitFor({ state: 'attached', timeout: 5000 }); ok('the page\'s script fetches a new row', await rows.count() === n + 1);
    const pick = (i, dc, ledger, amount) => rows.nth(i).evaluate((tr, [dc, ledger, amount]) => {
      const set = (s, v) => { const e = tr.querySelector(s); e.value = v; if (window.jQuery) jQuery(e).trigger('change'); else { e.dispatchEvent(new Event('input', { bubbles: true })); e.dispatchEvent(new Event('change', { bubbles: true })); } };
      set('select[name*="[dc]"]', dc); set('select[name*="[ledger_id]"]', ledger); set(`input[name*="[${dc === 'D' ? 'dr' : 'cr'}_amount]"]`, amount);
    }, [dc, ledger, amount]);
    await pick(0, 'D', '1', '125.50'); await page.waitForTimeout(600);
    ok('the ledger\'s balance arrives', /Dr|Cr/.test(await rows.nth(0).innerText()), await rows.nth(0).innerText());
    await page.screenshot({ path: `.work/shots/${which}-${vp.width}-entry.png` });
    await prog.locator('input[name*="[date]"], input[name=date]').first().evaluate(e => { e.value = e.type === 'date' ? '2026-03-16' : '16-Mar-2026'; });
    await prog.locator('textarea[name*=narration]').fill('Typed in the browser');
    // Rows the person leaves empty stay; the last filled one balances the first.
    let credit = -1; for (let i = 1; i < await rows.count(); i++) if (await rows.nth(i).locator('select[name*="[dc]"]').inputValue() === 'C') credit = i;
    await pick(credit < 0 ? 1 : credit, 'C', '13', '125.50');
    await prog.locator('input[type=submit],button[type=submit]').first().click();
    const saved = await at(/entries(\/index)?(\/|$)/);
    ok('an entry saves', !/add/.test(saved), saved + ' ' + (await prog.locator('body').innerText()).slice(0, 400));
    await go('/entries/view/receipt/161'); await at(/view/);
    ok('and can be opened', /Typed in the browser/.test(await prog.locator('body').innerText()));
    await prog.getByRole('link', { name: 'Delete' }).or(prog.getByRole('button', { name: 'Delete' })).first().click();
    const box = prog.getByRole('dialog').or(prog.locator('dialog[open]')).first(); await box.waitFor({ timeout: 3000 });
    await box.getByRole('button', { name: 'Cancel' }).click(); await page.waitForTimeout(300);
    ok('"Cancel" keeps it', /view/.test(await app.locator('input').first().inputValue()));
    await prog.getByRole('link', { name: 'Delete' }).or(prog.getByRole('button', { name: 'Delete' })).first().click();
    await box.getByRole('button', { name: /OK|Yes|Delete/ }).click();
    ok('"OK" deletes it', !/view/.test(await at(/entries(\/index)?$/)));
    await go('/entries/view/receipt/161'); ok('it is gone', !/Typed in the browser/.test(await prog.locator('body').innerText()));

    await go('/reports/trialbalance/downloadcsv:true'); await page.waitForTimeout(200);
    ok('a download is shown as text', /offers this as a file/.test(await prog.locator('body').innerText()));
    await go('/reports/trialbalance'); await at(/trialbalance/);
    await prog.getByRole('link', { name: /print/i }).or(prog.getByRole('button', { name: /print/i })).first().click();
    ok('the print window opens in the pane', /print:?/.test(await at(/print/)));
    const m = await host.evaluate(async w => {
      const r = await apps[w].request({ path: '/wzusers/add' }), f = [...new DOMParser().parseFromString(r.text, 'text/html').forms].find(f => f.querySelector('[name*=username]')), q = new URLSearchParams(new FormData(f));
      for (const [k, v] of Object.entries({ username: 'kim', password: 'kimkim', fullname: 'Kim', email: 'kim@example.com' })) q.set(f.querySelector(`[name*=${k}]`).name, v);
      const s = await apps[w].request({ method: 'POST', path: f.getAttribute('action'), body: q.toString(), headers: { 'content-type': 'application/x-www-form-urlencoded' } });
      return { n: s.mails.length, path: s.path, text: s.mails[0]?.text.slice(0, 200) };
    }, which);
    ok('mail is kept and shown', m.n === 1, JSON.stringify(m));
    const back = await host.evaluate(async w => { const t = performance.now(); const r = await apps[w].reset(); return [r.path, Math.round(performance.now() - t)]; }, which);
    ok(`starting data again (${back[1]} ms)`, /dashboard/.test(back[0]));
  } catch (e) { ok('ran to the end', false, e.message.slice(0, 900)); await page.screenshot({ path: `.work/shots/${which}-${vp.width}-failed.png` }); }
  ok('no script errors', !errors.length, errors.join('\n      '));
  await page.close();
}
await browser.close(); server.close(); process.exit(failed ? 1 : 0);
