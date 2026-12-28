// demo.js — a real PHP program running inside the page.
//   import { mount } from './demo.js';
//   const app = mount(element, { which: 'old', path: '/entries', autologin: 'admin', account: 1 });
//   await app.ready;  app.go('/reports/trialbalance');  app.path;  app.reset();  app.destroy();
//   app.on('page', e => …)  e.path, e.method, e.status; e.asked is what the person did, e.by is
//   undefined for a person and 'link' or 'start' otherwise. other.repeat(e) does the same there.
// Everything is asked of a worker (worker-old.js, worker-new.js); no server and no service worker.
const HERE = new URL('.', import.meta.url).href;
const PASSWORD = 'demo1234';
let index;
export const programs = () => index ||= fetch(new URL('programs.json', HERE)).then(r => { if (!r.ok) throw new Error('programs.json: HTTP ' + r.status); return r.json(); });

// Runs inside the program's page. It catches what a browser would send to a server.
function bridge(at, clock) {
  const host = m => parent.postMessage({ demo: 1, ...m }, '*');
  const resolve = u => { try { const x = new URL(u, 'http://app.local' + at); return x; } catch { return null; } };
  const go = (u, o = {}) => { const x = resolve(u); if (!x) return; if (x.host !== 'app.local') return host({ t: 'outside', url: x.href }); host({ t: 'go', path: x.pathname + x.search, hash: x.hash, ...o }); };
  const Real = Date, shift = clock - Real.now();
  window.Date = class Date extends Real { constructor(...a) { a.length ? super(...a) : super(Real.now() + shift); } static now() { return Real.now() + shift; } };
  window.__app = { set href(u) { go(String(u)); }, assign: go, replace: u => go(u, { replace: 1 }), reload: () => host({ t: 'reload' }) };
  window.open = (u) => { if (u) go(u, { popup: 1 }); return null; };
  window.print = () => host({ t: 'note', text: 'Printing is switched off on this page.' });
  const box = (text, yes) => {
    const d = document.createElement('div');
    d.setAttribute('role', 'dialog'); d.setAttribute('data-demo-dialog', '');
    d.style.cssText = 'position:fixed;inset:0;z-index:2147483647;background:rgba(0,0,0,.45);display:flex;align-items:flex-start;justify-content:center;padding:12vh 16px;font:16px/1.4 system-ui,sans-serif';
    d.innerHTML = '<div style="background:#fff;color:#111;border-radius:8px;padding:20px;max-width:360px;width:100%"><p style="margin:0 0 16px"></p><div style="display:flex;gap:8px;justify-content:flex-end"></div></div>';
    d.querySelector('p').textContent = text;
    const add = (label, f) => { const b = document.createElement('button'); b.type = 'button'; b.textContent = label;
      b.style.cssText = 'min-height:44px;min-width:72px;padding:0 16px;font:inherit;border:1px solid #888;border-radius:6px;background:#fff;color:#111';
      b.onclick = e => { e.stopPropagation(); d.remove(); f && f(); }; d.querySelector('div > div').append(b); return b; };
    if (yes) add('Cancel'); const ok = add('OK', yes);
    document.body.append(d); ok.focus();
  };
  // confirm() must answer at once, so the first answer is no; "OK" repeats the click with a yes.
  let granted = false;
  window.confirm = text => {
    if (granted) { granted = false; return true; }
    const ev = window.event, by = ev && ev.type === 'submit' ? null : ev && ev.target && (ev.target.closest('a,button,input') || ev.target), form = ev && ev.type === 'submit' && ev.target, with_ = ev && ev.submitter;
    box(String(text), () => { granted = true; try { form ? form.requestSubmit(with_ || undefined) : by && by.click(); } finally { granted = false; } });
    return false;
  };
  window.alert = text => box(String(text));
  const send = (form, by) => {
    const data = new FormData(form);
    if (by && by.name) data.append(by.name, by.value);
    const method = ((by && by.getAttribute('formmethod')) || form.getAttribute('method') || 'get').toUpperCase();
    const action = (by && by.getAttribute('formaction')) || form.getAttribute('action') || at;
    const q = new URLSearchParams(); for (const [k, v] of data) if (typeof v === 'string') q.append(k, v);
    if (method === 'GET') return go(action.split(/[?#]/)[0] + '?' + q);
    if (/multipart/i.test(form.getAttribute('enctype') || '')) {
      const r = new Response(data); // its content-type carries the boundary
      return r.arrayBuffer().then(b => go(action, { method, body: new Uint8Array(b), type: r.headers.get('content-type') }));
    }
    go(action, { method, body: q.toString(), type: 'application/x-www-form-urlencoded' });
  };
  HTMLFormElement.prototype.submit = function () { send(this); };
  window.addEventListener('submit', e => { if (e.defaultPrevented) return; e.preventDefault(); send(e.target, e.submitter); });
  window.addEventListener('click', e => {
    const a = e.target.closest && e.target.closest('a[href],area[href]');
    if (!a || e.defaultPrevented) return;
    const h = a.getAttribute('href');
    if (/^(javascript|mailto|tel):/i.test(h)) return;
    if (h[0] === '#') { e.preventDefault(); const to = h.length > 1 && document.getElementById(decodeURIComponent(h.slice(1))); to ? to.scrollIntoView() : h === '#' && scrollTo(0, 0); return; }
    const x = resolve(h);
    if (x && x.host !== 'app.local') { a.target = '_blank'; a.rel = 'noopener'; return; } // the viewer opens it outside
    e.preventDefault(); go(h);
  });
  // Requests made by the program's scripts.
  const waiting = new Map(); let n = 0;
  window.addEventListener('message', e => { if (e.source !== parent || !e.data || e.data.demo !== 1) return; const f = waiting.get(e.data.id); if (f) { waiting.delete(e.data.id); f(e.data); } });
  const ask = (method, u, headers, body) => new Promise((ok, no) => {
    const x = resolve(u); if (!x || x.host !== 'app.local') return no(new Error('blocked: ' + u));
    const id = ++n; waiting.set(id, r => r.error ? no(new Error(r.error)) : ok(r)); host({ t: 'ask', id, method, path: x.pathname + x.search, headers, body });
  });
  const plain = async b => b == null ? [undefined] : typeof b === 'string' ? [b, 'text/plain;charset=UTF-8'] : await (async r => [new Uint8Array(await r.arrayBuffer()), r.headers.get('content-type')])(new Response(b));
  window.XMLHttpRequest = class extends EventTarget {
    constructor() { super(); this.readyState = 0; this.status = 0; this.statusText = ''; this.responseText = ''; this.response = ''; this.responseType = ''; this.upload = new EventTarget(); this._h = {}; }
    open(m, u) { this._m = m.toUpperCase(); this._u = u; this._to(1); }
    setRequestHeader(k, v) { this._h[k.toLowerCase()] = v; }
    overrideMimeType() {}
    abort() { this._gone = true; }
    getResponseHeader(k) { return k.toLowerCase() === 'content-type' ? this._t || null : null; }
    getAllResponseHeaders() { return this._t ? 'content-type: ' + this._t + '\r\n' : ''; }
    _fire(t) { const e = new Event(t); this.dispatchEvent(e); if (typeof this['on' + t] === 'function') this['on' + t](e); }
    _to(s) { this.readyState = s; this._fire('readystatechange'); }
    async send(b) {
      try {
        const [body, type] = await plain(b); if (type && !this._h['content-type']) this._h['content-type'] = type;
        const r = await ask(this._m, this._u, this._h, body); if (this._gone) return;
        this.status = r.status; this.statusText = String(r.status); this._t = r.type; this.responseText = r.text;
        this.response = this.responseType === 'json' ? JSON.parse(r.text) : r.text; this._to(4); this._fire('load');
      } catch { if (this._gone) return; this._to(4); this._fire('error'); }
      this._fire('loadend');
    }
  };
  window.fetch = async (u, o = {}) => {
    const h = {}; new Headers(o.headers || {}).forEach((v, k) => { h[k] = v; });
    const [body, type] = await plain(o.body); if (type && !h['content-type']) h['content-type'] = type;
    const r = await ask((o.method || 'GET').toUpperCase(), String(u.url || u), h, body);
    return new Response(r.text, { status: r.status, headers: { 'content-type': r.type } });
  };
  document.addEventListener('DOMContentLoaded', () => host({ t: 'shown' }));
}

const CSS = `:host{display:block;height:100%}*{box-sizing:border-box}
.f{display:flex;flex-direction:column;height:100%;min-height:320px;background:#fff;color:#1b1b1b;font:14px/1.4 system-ui,sans-serif;color-scheme:light}
.b{display:flex;gap:6px;align-items:center;padding:6px;border-bottom:1px solid #c9ccd1;background:#eef0f2}
.b button{min-width:44px;min-height:44px;border:0;border-radius:6px;background:none;color:inherit;font:inherit;cursor:pointer}.b button:hover{background:#dcdfe3}.b button:disabled{opacity:.35;cursor:default}
.b svg{width:20px;height:20px;display:block;margin:auto;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.b form{flex:1;min-width:0;margin:0}.b input{width:100%;height:44px;border:1px solid #c9ccd1;border-radius:6px;padding:0 10px;font:16px system-ui,sans-serif;background:#fff;color:inherit}
:focus-visible{outline:2px solid #1c62d6;outline-offset:1px}
.v{position:relative;flex:1;min-height:0;overflow:hidden}.v iframe{position:absolute;inset:0;width:100%;height:100%;border:0;background:#fff}
.busy{position:absolute;left:0;top:0;height:3px;width:35%;background:#1c62d6;animation:s 1s linear infinite;z-index:3}@keyframes s{from{left:-35%}to{left:100%}}@media(prefers-reduced-motion:reduce){.busy{animation:none;width:100%}}
.w{position:absolute;inset:0;display:flex;flex-direction:column;justify-content:center;padding:24px;gap:10px;background:#fff;z-index:2}.w progress{width:100%;height:14px;accent-color:#1c62d6}.w p{margin:0;overflow-wrap:anywhere}
.n{position:absolute;left:8px;right:8px;bottom:8px;padding:12px 14px;background:#222;color:#fff;border-radius:8px;z-index:4}
.m{position:absolute;inset:0;overflow:auto;background:#fff;padding:16px;z-index:5}.m pre{white-space:pre-wrap;overflow-wrap:anywhere;background:#f4f5f6;padding:10px;font-size:13px}.m a{color:#1c62d6}
[hidden]{display:none!important}`;
const ICON = { back: '<path d="M15 5l-7 7 7 7"/>', reload: '<path d="M19 12a7 7 0 1 1-2-5M19 4v4h-4"/>', mail: '<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M4 7l8 6 8-6"/>' };
const mb = n => (n / 1e6).toFixed(1) + ' MB';
const el = (tag, props = {}, ...kids) => { const e = Object.assign(document.createElement(tag), props); e.append(...kids); return e; };

async function startWorker(url) {
  // A frame without an origin may not start a worker from a file, but may from a blob.
  if (self.origin !== 'null') { try { return new Worker(url); } catch { /* fall through */ } }
  const r = await fetch(url); if (!r.ok) throw new Error(url + ': HTTP ' + r.status);
  return new Worker(URL.createObjectURL(new Blob([await r.text()], { type: 'text/javascript' })));
}

export function mount(element, { which = 'old', path = '/', autologin = '', account = 1, bar = true } = {}) {
  const root = element.shadowRoot || element.attachShadow({ mode: 'open' });
  root.replaceChildren();
  const button = (n, label) => { const b = el('button', { type: 'button', title: label }); b.setAttribute('aria-label', label); b.innerHTML = `<svg viewBox="0 0 24 24" aria-hidden="true">${ICON[n]}</svg>`; return b; };
  const back = button('back', 'Back'), again = button('reload', 'Reload'), mail = button('mail', 'E-mails the program sent');
  const address = el('input', { type: 'text', spellcheck: false, autocapitalize: 'off', disabled: true }); address.setAttribute('aria-label', 'Address inside the program');
  const form = el('form', {}, address), view = el('div', { className: 'v' }), top = el('div', { className: 'b', hidden: !bar }, back, again, form, mail);
  const busy = el('div', { className: 'busy', hidden: true }), note = el('div', { className: 'n', hidden: true }), mailbox = el('div', { className: 'm', hidden: true });
  note.setAttribute('role', 'status');
  const meter = el('progress', { max: 1, value: 0 }), said = el('p', { textContent: 'Loading' }), wait = el('div', { className: 'w' }, said, meter);
  view.append(wait, busy, note, mailbox);
  root.append(el('style', { textContent: CSS }), el('div', { className: 'f' }, top, view));
  back.disabled = again.disabled = mail.disabled = true;

  let worker, seq = 0, frame, now, stack = [], mails = [], gone = false, noteTimer, turn = 0;
  const open = new Map(), heard = {};
  const emit = (t, v) => (heard[t] || []).forEach(f => f(v));
  const call = (cmd, a = {}) => new Promise((ok, no) => { const id = ++seq; open.set(id, { ok, no }); worker.postMessage({ id, cmd, ...a }); });
  const tell = text => { note.textContent = text; note.hidden = false; clearTimeout(noteTimer); noteTimer = setTimeout(() => { note.hidden = true; }, 5000); };
  const collect = r => { if (r.mails.length) { mails.push(...r.mails); mail.disabled = false; tell(r.mails.length === 1 ? `E-mail to ${r.mails[0].to.join(', ')} kept here instead of sent. Open it with the envelope.` : `${r.mails.length} e-mails kept here instead of sent.`); emit('mail', r.mails); } return r; };
  const request = async a => { const r = collect(await call('request', a)); emit('request', r); return r; };

  function show(r, hash) {
    now = r; address.value = r.path;
    let html = r.text;
    const name = /filename="?([^";]+)/i.exec(r.disposition);
    if (/attachment/i.test(r.disposition) || !/html/.test(r.type)) {
      const esc = s => s.replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[c]));
      html = `<!DOCTYPE html><html><head><meta charset="utf-8"></head><body style="font:15px/1.5 system-ui,sans-serif;margin:16px"><p>The program offers this as a file${name ? ': <b>' + esc(name[1]) + '</b>' : ''}. Here it is as text.</p><pre style="background:#f4f5f6;padding:12px;overflow:auto;font-size:13px">${esc(r.text)}</pre></body></html>`;
    }
    const code = `<script>(${bridge})(${JSON.stringify(r.path).replace(/</g, '\\u003c')},${Date.UTC(2026, 2, 16, 9)});</` + 'script>';
    html = /<head[^>]*>/i.test(html) ? html.replace(/<head[^>]*>/i, m => m + code) : code + html;
    const f = el('iframe', { title: 'The program', srcdoc: html });
    f.setAttribute('sandbox', 'allow-scripts allow-forms allow-popups allow-popups-to-escape-sandbox');
    f.style.visibility = 'hidden'; // the old page stays until the new one can be seen
    const mine = f; let done;
    const shown = new Promise(ok => { done = ok; });
    f.reveal = () => { if (frame !== mine) return done(); f.style.visibility = ''; for (const o of view.querySelectorAll('iframe')) if (o !== mine) o.remove(); wait.hidden = true; done(); };
    f.addEventListener('load', () => f.reveal());
    frame = f; view.append(f);
    emit('page', r);
    return shown;
  }
  async function go(p, { method, body, type, replace, quiet, by } = {}) {
    if (gone) return;
    const mine = ++turn, at = now?.path;
    mailbox.hidden = true; busy.hidden = false;
    try {
      const r = await request({ path: p, method, body, headers: type ? { 'content-type': type } : {}, page: true });
      if (mine !== turn) return r;
      Object.assign(r, { by, asked: { method: method || 'GET', path: p, body, type, at } });
      if (now && !replace && !quiet && now.path !== r.path) stack.push(now.path);
      back.disabled = !stack.length;
      await show(r);
      return r;
    } catch (e) { tell('The program stopped: ' + String(e.message).split('\n')[0] + ' Your data is kept; try again.'); emit('error', e); }
    finally { if (mine === turn) busy.hidden = true; }
  }
  back.onclick = () => { const p = stack.pop(); back.disabled = !stack.length; if (p) go(p, { quiet: 1 }); };
  again.onclick = () => now && go(now.path, { quiet: 1 });
  form.onsubmit = e => { e.preventDefault(); let p = address.value.trim(); if (p[0] !== '/') p = '/' + p; go(p); };
  mail.onclick = () => {
    if (!mailbox.hidden) { mailbox.hidden = true; return; }
    mailbox.replaceChildren(...mails.map(m => {
      const pre = el('pre'), text = m.text || m.html.replace(/<[^>]+>/g, ' ');
      // Links in a mail lead back into the program.
      for (const part of text.split(/(https?:\/\/app\.local\/[^\s"'<>]*)/)) {
        const a = part.startsWith('http://app.local') && el('a', { href: '#', textContent: part, onclick: e => { e.preventDefault(); const u = new URL(part); go(u.pathname + u.search); } });
        pre.append(a || part);
      }
      return el('div', {}, el('strong', { textContent: m.subject }), el('div', { textContent: 'To ' + m.to.join(', ') }), pre);
    }).reverse()); mailbox.hidden = false;
  };
  const onMessage = async e => {
    if (!frame || e.source !== frame.contentWindow || !e.data || e.data.demo !== 1) return;
    const m = e.data;
    if (m.t === 'shown') frame.reveal();
    else if (m.t === 'go') go(m.path, m);
    else if (m.t === 'reload') again.onclick();
    else if (m.t === 'note') tell(m.text);
    else if (m.t === 'outside') tell('That leads to another site: ' + m.url);
    else if (m.t === 'ask') {
      const to = e.source; let a;
      try { const r = await request({ method: m.method, path: m.path, headers: { 'x-requested-with': 'XMLHttpRequest', ...m.headers }, body: m.body }); a = { status: r.status, type: r.type, text: r.text }; } catch (x) { a = { error: x.message }; }
      to.postMessage({ demo: 1, id: m.id, ...a }, '*');
    }
  };
  addEventListener('message', onMessage);

  // Does what was done in another program of this kind: opens the same page, or sends the same
  // form with this one's own tokens. `e` is the other one's "page" event; ours carries by: 'link'.
  async function repeat(e, by = 'link') {
    const { method, path: p, body, type, at } = e.asked;
    if (method === 'GET') return go(p, { by });
    if (typeof body !== 'string' || !at) return go(e.path, { by });
    const secret = k => /_Token|_csrfToken/.test(k), doc = new DOMParser().parseFromString((await request({ path: at })).text, 'text/html');
    const names = new Set(new URLSearchParams(body).keys()), bare = u => u.split(/[?#]/)[0].replace(/\/$/, '');
    const f = [...doc.forms].find(f => bare(f.getAttribute('action') || at) === bare(p) && [...f.elements].some(x => secret(x.name) || names.has(x.name)));
    if (!f) return go(e.path, { by });
    const q = new URLSearchParams();
    for (const x of f.elements) if (secret(x.name)) q.append(x.name, x.value);
    for (const [k, v] of new URLSearchParams(body)) if (!secret(k)) q.append(k, v);
    return go(p, { by, method, type, body: q.toString() });
  }

  // Fills in and sends a form of the program itself, so no door is opened that a person lacks.
  async function fill(p, pick) {
    const r = await request({ path: p }), doc = new DOMParser().parseFromString(r.text, 'text/html');
    for (const f of doc.forms) {
      const v = pick(f); if (!v) continue;
      const q = new URLSearchParams();
      for (const i of f.elements) if (i.name && !i.disabled && !/^(submit|button|image|file)$/.test(i.type) && !(/^(checkbox|radio)$/.test(i.type) && !i.checked)) q.append(i.name, i.value);
      for (const [k, x] of v) q.set(k, x);
      return request({ method: 'POST', path: f.getAttribute('action') || r.path, body: q.toString(), headers: { 'content-type': 'application/x-www-form-urlencoded' } });
    }
    throw new Error('no such form at ' + p);
  }
  async function login(user) {
    await fill('/wzusers/login', f => { const p = f.querySelector('input[type=password]'), u = f.querySelector('input[name*=username]'); return p && u && [[u.name, user], [p.name, PASSWORD]]; });
    if (account) await fill('/wzusers/account', f => { const s = f.querySelector('[name*=wzaccount_id]'); return s && [[s.name, String(account)]]; });
  }

  async function start() {
    const all = await programs(), program = all[which];
    if (!program) throw new Error('This page has no "' + which + '" program yet.');
    worker = await startWorker(new URL(program.worker, HERE).href);
    if (gone) return worker.terminate();
    worker.onmessage = e => {
      const m = e.data;
      if (m.t === 'progress') {
        if (m.stage === 'download') { meter.max = m.total; meter.value = m.got; said.textContent = `Loading ${program.label}: ${mb(m.got)} of ${mb(m.total)}`; }
        else { meter.removeAttribute('value'); said.textContent = `Starting ${program.label}`; }
        emit('progress', m);
      } else { const w = open.get(m.id); open.delete(m.id); m.error ? w.no(new Error(m.error)) : w.ok(m.v); }
    };
    worker.onerror = e => { for (const w of open.values()) w.no(new Error(e.message || 'the worker failed')); open.clear(); };
    await call('init', { base: HERE, program });
    if (autologin) { said.textContent = `Signing in as ${autologin}`; await login(autologin); }
    const r = await go(path, { by: 'start' });
    address.disabled = again.disabled = false;
    return r;
  }
  const ready = start().catch(e => { meter.hidden = true; said.textContent = 'Could not start: ' + e.message; emit('error', e); throw e; });
  ready.catch(() => {});
  return {
    ready, go, repeat, request, login,
    get path() { return now?.path ?? null; },
    on: (t, f) => { (heard[t] ||= []).push(f); },
    // Back to the starting data and signed in as before.
    reset: async () => { await call('reset'); mails = []; mail.disabled = true; stack = []; if (autologin) await login(autologin); return go(path, { replace: 1, by: 'start' }); },
    php: code => call('php', { code }),
    destroy: () => { gone = true; worker?.terminate(); removeEventListener('message', onMessage); root.replaceChildren(); },
  };
}
