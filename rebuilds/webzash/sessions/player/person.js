// person.js — someone at a real browser. Every page is loaded, its scripts run, and forms are
// filled and sent through the page itself, so the recording holds what a browser would send.
const http = require('http'), fs = require('fs'), path = require('path'), crypto = require('crypto');
const STATIC = /^\/(webzash\/(css|js|img|fonts)\/|css\/|js\/|img\/|favicon)/;

class Dice { // random choices from a seed the caller keeps
  constructor(seed) { this.seed = seed; this.n = 0; this.pool = Buffer.alloc(0); }
  next() {
    if (this.pool.length < 6) this.pool = crypto.createHash('sha512').update(this.seed + ':' + this.n++).digest();
    const v = this.pool.readUIntBE(0, 6); this.pool = this.pool.subarray(6); return v / 2 ** 48;
  }
  int(a, b) { return a + Math.floor(this.next() * (b - a + 1)); }
  chance(p) { return this.next() < p; }
  pick(l) { return l[Math.floor(this.next() * l.length)]; }
  some(l, n) { const c = [...l], o = []; while (o.length < n && c.length) o.push(c.splice(Math.floor(this.next() * c.length), 1)[0]); return o; }
  weighted(l) { let t = l.reduce((s, x) => s + x[1], 0) * this.next(); for (const [v, w] of l) if ((t -= w) < 0) return v; return l[l.length - 1][0]; }
}

class Person {
  constructor(browser, base, mailbox, dice, limit) { Object.assign(this, { browser, base, mailbox, dice, limit, requests: 0, cache: Person.cache }); }
  async open() {
    this.ctx = await this.browser.newContext({ acceptDownloads: true, viewport: { width: 1280, height: 900 } });
    await this.ctx.route(u => STATIC.test(u.pathname) || u.origin !== this.base, async r => { // styles and scripts once per run
      const u = new URL(r.request().url()); if (u.origin !== this.base) return r.abort();
      let c = this.cache.get(u.pathname);
      if (!c) { const a = await r.fetch(); c = { status: a.status(), headers: a.headers(), body: await a.body() }; delete c.headers['content-length']; this.cache.set(u.pathname, c); }
      return r.fulfill(c);
    });
    this.ctx.on('request', r => { const u = new URL(r.url()); if (u.origin === this.base && !STATIC.test(u.pathname)) this.requests++; });
    this.page = await this.tab();
  }
  async tab() {
    const p = await this.ctx.newPage(); p.setDefaultTimeout(15000);
    p.on('dialog', d => (this.sayNo ? d.dismiss() : d.accept()).catch(() => {})); return p;
  }
  async close() { await this.ctx.close(); }
  full() { return this.requests >= this.limit; }
  wait(s) { return new Promise(ok => http.get(`${this.base}/__wait/${Math.round(s)}`, r => { r.resume(); r.on('end', ok); }).on('error', ok)); }
  async think() { if (this.dice.chance(.6)) await this.wait(this.dice.weighted([[this.dice.int(2, 20), 8], [this.dice.int(20, 180), 3], [this.dice.int(200, 1500), .5]])); }

  async idle() { await this.page.waitForFunction(() => !window.jQuery || !jQuery.active, null, { timeout: 15000 }).catch(() => {}); }
  async nav(act) {
    const p = this.page; let left = false; const seen = r => { if (r.isNavigationRequest() && r.frame() === p.mainFrame()) left = true; };
    p.on('request', seen); const w = p.waitForNavigation({ waitUntil: 'load', timeout: 40000 }).catch(() => 0);
    await act(); for (let i = 0; i < 25 && !left; i++) await p.waitForTimeout(20);
    p.off('request', seen); if (left) await w; await this.idle();
  }
  path() { return this.page.url().replace(this.base, ''); }
  async type(p) { await this.think(); await this.page.goto(this.base + p, { waitUntil: 'load', timeout: 40000 }).catch(() => {}); await this.idle(); } // typed or bookmarked
  has(sel) { return this.page.evaluate(s => document.querySelectorAll(s).length, sel).catch(() => 0); }
  text(sel) { return this.page.evaluate(s => [...document.querySelectorAll(s)].map(e => e.textContent.trim()), sel).catch(() => []); }
  async links(rx) { const l = await this.page.evaluate(() => [...document.querySelectorAll('a[href]')].filter(a => !/window\.open/.test(a.getAttribute('onclick') || '')).map(a => a.getAttribute('href'))).catch(() => []); return [...new Set(l)].filter(h => rx.test(h)); }
  async click(sel, n = 0) {
    await this.think();
    await this.nav(() => this.page.evaluate(([s, n]) => { const l = document.querySelectorAll(s); l[Math.min(n, l.length - 1)]?.click(); }, [sel, n]).catch(() => {}));
  }
  async go(p) { // by a link on the page when there is one
    const sel = `a[href="${p.replace(/["\\]/g, '\\$&')}"]:not([onclick*="window.open"])`;
    if (await this.has(sel)) await this.click(sel); else await this.type(p);
  }
  async back() { await this.think(); await this.page.goBack({ waitUntil: 'load', timeout: 20000 }).catch(() => {}); await this.idle(); }
  async reload() { await this.think(); await this.nav(() => this.page.evaluate(() => { setTimeout(() => location.replace(location.href), 0); }).catch(() => {})); }
  async download(sel, n = 0) {
    if (!await this.has(sel)) return; await this.think(); const p = this.page, w = p.waitForEvent('download', { timeout: 15000 }).catch(() => null);
    await p.evaluate(([s, n]) => { const l = document.querySelectorAll(s); l[Math.min(n, l.length - 1)]?.click(); }, [sel, n]).catch(() => {});
    const d = await w; if (d) await d.path().catch(() => {}); await this.idle();
  }
  async print(n = 0) {
    if (!await this.has('a[onclick*="window.open"]')) return; await this.think(); const w = this.ctx.waitForEvent('page', { timeout: 8000 }).catch(() => null);
    await this.page.evaluate(n => { const l = document.querySelectorAll('a[onclick*="window.open"]'); l[Math.min(n, l.length - 1)]?.click(); }, n).catch(() => {});
    const q = await w; if (q) { await q.waitForLoadState('load').catch(() => {}); await q.close().catch(() => {}); }
  }

  // {"Tag.title": "x"} fills data[Tag][title]; true/false ticks a box; a list chooses several.
  async fill(values, { forge = false } = {}) {
    await this.page.evaluate(([values, forge]) => {
      for (const [k, v] of Object.entries(values)) {
        const name = 'data' + k.split('.').map(x => `[${x}]`).join('');
        const all = [...document.getElementsByName(name), ...document.getElementsByName(name + '[]')].filter(e => e.type !== 'hidden');
        const fire = e => window.jQuery ? jQuery(e).trigger('change') : e.dispatchEvent(new Event('change', { bubbles: true }));
        for (const e of all) {
          if (e.type === 'checkbox') { if (forge && v === '7') e.value = v; const on = Array.isArray(v) ? v.map(String).includes(e.value) : !!v; if (e.checked !== on) { e.checked = on; fire(e); } }
          else if (e.type === 'radio') { if (e.value === String(v)) { e.checked = true; fire(e); } }
          else if (e.tagName === 'SELECT') { const want = (Array.isArray(v) ? v : [v]).map(String); if (forge && v !== '' && ![...e.options].some(o => want.includes(o.value))) e.add(new Option('?', want[0])); // as someone would with the browser's own tools
            for (const o of e.options) o.selected = want.includes(o.value); fire(e); }
          else { e.value = v; fire(e); }
        }
      }
    }, [values, forge]).catch(() => {});
    await this.idle();
  }
  fields() { // what the main form offers
    return this.page.evaluate(() => {
      const f = document.querySelector('#content form:not([name^=post_]):not(#emailSubmit)') || document.querySelector('form:not([name^=post_])'); if (!f) return [];
      const seen = {};
      for (const e of f.elements) { const m = /^data\[(\w+)\]\[(\w+)\](\[\])?$/.exec(e.name || ''); if (!m || m[1] === '_Token' || e.type === 'hidden') continue;
        seen[m[1] + '.' + m[2]] = { name: m[1] + '.' + m[2], type: e.tagName === 'SELECT' ? 'select' : e.type, many: !!m[3], value: e.value, options: e.options ? [...e.options].filter(o => !o.disabled).map(o => o.value) : null }; }
      return Object.values(seen);
    }).catch(() => []);
  }
  // The visitor's browser lets everything through, as an old one does; the program must cope by itself.
  async submit({ form = '#content form:not([name^=post_]):not(#emailSubmit), form:not([name^=post_]):not(#emailSubmit)', nth = 0, twice = false, token } = {}) {
    await this.think();
    await this.nav(() => this.page.evaluate(async ([s, nth, twice, token]) => {
      const f = document.querySelectorAll(s)[nth]; if (!f) return; f.noValidate = true;
      for (const e of f.querySelectorAll('[name^="data[_Token]"]')) { if (token === 'none') e.remove(); else if (token === 'bad' && /key/.test(e.name)) e.value = 'f'.repeat(e.value.length); }
      if (twice) await fetch(f.action, { method: 'POST', redirect: 'manual', body: new URLSearchParams(new FormData(f)) }).catch(() => {});
      const b = f.querySelector('[type=submit]'); setTimeout(() => b ? b.click() : f.submit(), 0);
    }, [form, nth, twice, token]).catch(() => {}));
  }
  async remove(action, n = 0) { // the "Delete" link beside a row: it asks, then posts a small hidden form
    await this.think(); const before = this.requests;
    const run = () => this.page.evaluate(([a, n]) => { const l = [...document.querySelectorAll('form[name^=post_]')].filter(f => f.getAttribute('action').startsWith(a)); const f = l[Math.min(n, l.length - 1)]; if (!f) return;
      const b = [...document.querySelectorAll('a[onclick]')].find(x => x.getAttribute('onclick').includes(f.name)); setTimeout(() => b && b.click(), 0); }, [action, n]).catch(() => {});
    if (this.sayNo) { await run(); await this.page.waitForTimeout(300); } else await this.nav(run);
    return this.requests > before;
  }
  mails() { // newest first: {text, link, password}
    const l = fs.readdirSync(this.mailbox).filter(f => f.endsWith('.eml')).map(f => path.join(this.mailbox, f)).sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs);
    return l.map(f => { const t = fs.readFileSync(f, 'utf8').replace(/=\r?\n/g, ''); return { text: t, link: (/https?:\/\/books\.example(\/wzusers\/verify\S*?k=[0-9a-f]+)/.exec(t) || [])[1]?.replace(/&amp;/g, '&'), password: (/Password : (\w+)/.exec(t) || [])[1] }; });
  }
}
Person.cache = new Map();
module.exports = { Person, Dice };
