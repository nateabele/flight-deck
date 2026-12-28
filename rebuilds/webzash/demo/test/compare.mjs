// compare.mjs old|new http://address-of-the-lab-app [max-pages]
// Is the browser version still the same program? Sends the same requests to it and to the real
// one (its own PHP and MariaDB, freshly seeded: ../lab.sh up N) and compares the answers.
import { createRequire } from 'node:module';
import { writeFileSync, mkdirSync } from 'node:fs';
import { serve } from './serve.mjs';
const { chromium } = createRequire('/opt/node-tools/node_modules/')('playwright');
const [which, lab, max = '120'] = process.argv.slice(2);
const server = await serve(0), port = server.address().port;
const browser = await chromium.launch(), page = await browser.newPage();
page.on('pageerror', e => console.log('page error:', e.message));
await page.goto(`http://127.0.0.1:${port}/index.html?only=${which}&login=&path=/wzusers/login`);
await page.waitForFunction(w => window.apps?.[w], which);
await page.evaluate(w => apps[w].ready.then(() => 1), which);

// A kept connection may be closed by a server whose clock was moved.
const again = async (u, o) => { for (let n = 0; ; n++) try { return await fetch(u, o); } catch (e) { if (n > 3 || !e.cause) throw e; } };
const jar = new Map();
async function real({ method = 'GET', path, body }) {
  for (let n = 0; n < 12; n++) {
    const r = await again(lab + path, { method, body, redirect: 'manual', headers: { cookie: [...jar].map(([k, v]) => k + '=' + v).join('; '), ...(body ? { 'content-type': 'application/x-www-form-urlencoded' } : {}) } });
    for (const c of r.headers.getSetCookie()) { const [k, v] = c.split(';')[0].split(/=(.*)/); v && v !== 'deleted' ? jar.set(k, v) : jar.delete(k); }
    const to = r.headers.get('location'); if (!to || r.status < 300 || r.status > 399) return { path, status: r.status, text: await r.text() };
    const u = new URL(to, lab + path); path = u.pathname + u.search; method = 'GET'; body = undefined;
  }
}
const mine = a => page.evaluate(([w, a]) => apps[w].request({ ...a, headers: a.body ? { 'content-type': 'application/x-www-form-urlencoded' } : {} }).then(({ path, status, text, ms }) => ({ path, status, text, ms })).catch(e => ({ path: a.path, status: 0, text: String(e) })), [which, a]);
const clean = t => t.replaceAll(lab, 'http://app.local').replaceAll(encodeURIComponent(lab), encodeURIComponent('http://app.local'))
  .replace(/(name="(?:data\[_Token\]|_Token|_csrfToken)[^"]*"[^>]*?value=")[^"]*/g, '$1T').replace(/(value=")[^"]*("[^>]*name="(?:data\[_Token\]|_Token|_csrfToken))/g, '$1T$2')
  .replace(/csrfToken"? content="[^"]*/g, 'csrf').replace(/\[Entryitem\]\[\d{5,}\]/g, '[Entryitem][N]').replace(/Entryitem\d{5,}/g, 'EntryitemN').replace(/(post_|tab)[0-9a-f.]{8,}/g, '$1N')
  .replace(/id="Token(Fields|Unlocked)?\d+"/g, "id=Token").replace(/\?\d{10}/g, '?T').replace(/\d\d:\d\d:\d\d( [AP]M)?/g, 'HH:MM:SS').replace(/172\.\d+\.\d+\.\d+|127\.0\.0\.1/g, 'IP').replace(/[0-9a-f]{40}/g, 'HASH');
const around = (a = '', b = '') => { let i = 0; while (i < a.length && a[i] === b[i]) i++; return a.slice(Math.max(0, i - 90), i + 90); };
let unbuilt = new Set(), same = 0, diff = 0, slow = [], seen = new Set(); mkdirSync('.work/diff', { recursive: true });
// CLOCK=/tmp/lab/N/clock/now keeps the lab's clock moving with ours, or rows made "at the same second" sort by luck.
const t0 = Date.now();
async function step(a, b = a) {
  if (process.env.CLOCK) { const c = Buffer.alloc(8); c.writeBigInt64LE(BigInt(Math.floor((Date.UTC(2026, 2, 16, 9) + Date.now() - t0) / 1000))); writeFileSync(process.env.CLOCK, c); }
  const [r, m] = await Promise.all([real(a), mine(b)]);
  if (a.method === 'POST') await new Promise(ok => setTimeout(ok, 1100)); // logs sort by the second
  const x = clean(r.text), y = clean(m.text);
  slow.push([m.ms, b.path]);
  if (m.status === 501) unbuilt.add(b.path.split(/[/?]/).slice(1, 3).join('/'));
  else if (x === y && r.status === m.status && r.path === m.path) same++;
  else {
    diff++; const n = String(diff).padStart(3, '0'); writeFileSync(`.work/diff/${n}.lab.html`, x); writeFileSync(`.work/diff/${n}.demo.html`, y);
    const X = x.split('\n'), Y = y.split('\n'), i = X.findIndex((l, i) => l !== Y[i]);
    console.log(`DIFF ${n} ${a.method || 'GET'} ${a.path} lab ${r.status} ${r.path} demo ${m.status} ${m.path}\n   lab:  ${around(X[i], Y[i])}\n   demo: ${around(Y[i], X[i])}`);
  }
  return [r, m];
}
// Fills the form that holds a field, on both sides, each with its own tokens.
async function fill(path, field, values, action) {
  const got = await step({ path });
  const out = await page.evaluate(([got, field, values]) => got.map(r => {
    const d = new DOMParser().parseFromString(r.text, 'text/html'), f = [...d.forms].find(f => [...f.elements].some(e => e.name.includes(field)));
    if (!f) return null;
    const q = new URLSearchParams(), items = [...new Set([...f.elements].map(e => (e.name.match(/\[Entryitem\]\[(\d+)\]/) || [])[1]).filter(Boolean))];
    for (const e of f.elements) if (e.name && !/submit|button/.test(e.type) && !(/checkbox|radio/.test(e.type) && !e.checked)) for (const v of e.type === 'select-multiple' ? [...e.selectedOptions].map(o => o.value) : [e.value]) q.append(e.name, v);
    for (const [k, v] of Object.entries(values)) q.set(k.replace(/#(\d)/, (m, i) => items[i]), v);
    return { path: f.getAttribute('action') || r.path, body: q.toString() };
  }), [got, field, values]);
  if (got[1].status === 501) return got;
  if (!out[0] || !out[1]) { console.log('NO FORM', path, field); diff++; return got; }
  return step({ method: 'POST', ...out[0] }, { method: 'POST', ...out[1] });
}
async function crawl(from, limit) {
  const todo = [...from]; let n = 0;
  while (todo.length && n < limit) {
    const p = todo.shift(); if (seen.has(p)) continue; seen.add(p); n++;
    const [r] = await step({ path: p });
    for (const m of r.text.matchAll(/href="(\/[^"#]*)"/g)) { const h = m[1].replace(/&amp;/g, '&'); if (!/logout|\/webzash\/(css|js|img)|^\/(css|js|img)|delete/.test(h) && !seen.has(h)) todo.push(h); }
  }
}
export const login = (u, p = 'demo1234') => fill('/wzusers/login', 'username', { 'data[Wzuser][username]': u, 'data[Wzuser][password]': p });
const book = id => fill('/wzusers/account', 'wzaccount_id', { 'data[Wzuser][wzaccount_id]': id });
await login('admin', 'wrong'); await login('admin'); await book(1);
const each = ['/dashboard', '/accounts/show', '/entries', '/search', '/settings', '/logs', '/reports/balancesheet', '/reports/balancesheet/downloadcsv:true', '/reports/profitloss', '/reports/trialbalance', '/reports/trialbalance/downloadcsv:true', '/reports/ledgerstatement/ledgerid:1', '/reports/ledgerentries/ledgerid:1', '/reports/reconciliation/ledgerid:1/showall:1', '/entries/addrow/2', '/ledgers/cl?id=1', '/ledgers/cl?id=9', '/entries/printpreview/3'];
await crawl(each, +max);
const entry = { 'data[Entry][number]': '', 'data[Entry][date]': '16-Mar-2026', 'data[Entryitem][#0][dc]': 'D', 'data[Entryitem][#0][ledger_id]': 1, 'data[Entryitem][#0][dr_amount]': '125.5', 'data[Entryitem][#1][dc]': 'C', 'data[Entryitem][#1][ledger_id]': 13, 'data[Entryitem][#1][cr_amount]': '125.50', 'data[Entry][narration]': 'Zoë & <co>' };
await fill('/entries/add/receipt', '[Entryitem]', { ...entry, 'data[Entryitem][#1][cr_amount]': '1' });
await fill('/entries/add/receipt', '[Entryitem]', entry);
await fill('/entries/edit/receipt/161', '[Entryitem]', { ...entry, 'data[Entryitem][#0][dr_amount]': '99.99', 'data[Entryitem][#1][cr_amount]': '99.99' });
await step({ path: '/entries/view/receipt/161' });
await fill('/ledgers/add', '[name]', { 'data[Ledger][group_id]': 20, 'data[Ledger][name]': 'petty cash', 'data[Ledger][code]': '', 'data[Ledger][op_balance]': '10' });
await fill('/ledgers/add', '[name]', { 'data[Ledger][group_id]': 20, 'data[Ledger][name]': 'Insurance', 'data[Ledger][code]': '6200', 'data[Ledger][op_balance]': '10.129' });
await fill('/ledgers/add', '[name]', { 'data[Ledger][group_id]': 20, 'data[Ledger][name]': 'Insurance', 'data[Ledger][code]': '6200', 'data[Ledger][op_balance]': '10.5' });
await fill('/groups/add', '[name]', { 'data[Group][parent_id]': 14, 'data[Group][name]': 'Travel', 'data[Group][code]': 'TRV' });
await fill('/accounts/show', '_Token', {}); // the first delete button
await fill('/search', '[Search]', { 'data[Search][amount1_type]': 'GREATER', 'data[Search][amount1]': '3500' });
await fill('/search', '[Search]', { 'data[Search][narration]': 'PAID at' });
await fill('/reports/balancesheet', 'startdate', { 'data[Balancesheet][startdate]': '01-Jan-2026' });
await crawl(['/accounts/show?2', '/dashboard?2', '/reports/trialbalance?2', '/reports/balancesheet?2', '/reports/profitloss?2', '/logs?2'], 6);
await fill('/wzusers/add', '[username]', { 'data[Wzuser][username]': 'kim', 'data[Wzuser][password]': 'kimkim', 'data[Wzuser][fullname]': 'Kim', 'data[Wzuser][email]': 'kim@example.com' });
await fill('/wzaccounts/create', '[label]', { 'data[Wzaccount][label]': 'second', 'data[Wzaccount][name]': 'Second Co', 'data[Wzaccount][email]': 's@example.com', 'data[Wzaccount][fy_start]': '01-Jan-2026', 'data[Wzaccount][fy_end]': '31-Dec-2026', 'data[Wzaccount][db_datasource]': 'Database/Mysql', 'data[Wzaccount][db_database]': 'fresh1', 'data[Wzaccount][db_host]': 'db', 'data[Wzaccount][db_port]': '3306', 'data[Wzaccount][db_login]': 'webzash', 'data[Wzaccount][db_password]': 'webzash' });
seen.clear(); await crawl(['/admin/index', '/wzusers', '/wzaccounts', '/wzsettings/edit', '/wzsettings'], 24);
for (const [id, n] of [[5, 14], [2, 24], [3, 20], [4, 1]]) { await book(id); seen.clear(); await crawl(each, n); }
for (const u of ['dora', 'gus']) { await step({ path: '/wzusers/logout' }); await login(u); await book(1); seen.clear(); await crawl(['/dashboard', '/entries', '/accounts/show', '/reports/trialbalance', '/settings', '/wzusers'], 12); }
slow.sort((a, b) => b[0] - a[0]);
if (unbuilt.size) console.log('not rebuilt yet:', [...unbuilt].join(' '));
console.log(`${same} answers the same, ${diff} different. Median ${slow[slow.length >> 1][0]} ms, slowest ${slow.slice(0, 3).map(s => s.join(' ms ')).join(', ')}`);
await browser.close(); server.close(); process.exit(diff ? 1 : 0);
