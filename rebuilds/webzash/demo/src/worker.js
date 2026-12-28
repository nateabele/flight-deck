// One program (old or new) in one worker: PHP compiled to WebAssembly, the program's sources in
// memory, SQLite files as its databases. Built twice, once per PHP version (see build.sh).
import { loadPHPRuntime, PHP, setPhpIniEntries } from '@php-wasm/universal';
import * as loader from 'php-loader';

// Both programs live on the lab's day, inside the sample books' financial year.
const START = Date.UTC(2026, 2, 16, 9, 0, 0), shift = START - Date.now(), realNow = Date.now.bind(Date);
Date.now = () => realNow() + shift;

let php, pack, wasm, extra = {}, cookies = new Map(), mails = 0, assets = new Map();
const enc = new TextEncoder(), dec = new TextDecoder();
const unb64 = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));

async function load(base, files) {
  const total = files.reduce((n, f) => n + f.bytes, 0);
  let got = 0, last = 0;
  const say = force => { const t = performance.now(); if (force || t - last > 80) { last = t; postMessage({ t: 'progress', stage: 'download', got: Math.min(got, total), total }); } };
  say(true);
  return Promise.all(files.map(async f => {
    const r = await fetch(new URL(f.name, base));
    if (!r.ok) throw new Error(f.name + ': HTTP ' + r.status);
    const buf = new Uint8Array(f.bytes); let at = 0, own = 0;
    const parts = r.body.getReader();
    for (;;) {
      const { done, value } = await parts.read(); if (done) break;
      if (at + value.length > buf.length) throw new Error(f.name + ' is not the size the build recorded');
      buf.set(value, at); at += value.length; got += value.length; say();
    }
    if (at !== buf.length) throw new Error(f.name + ' arrived incomplete');
    say(true);
    // Built with GZ=1, a file is gzip whatever its name says.
    if (buf[0] === 0x1f && buf[1] === 0x8b) return new Uint8Array(await new Response(new Blob([buf]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer());
    return buf;
  }));
}

async function boot(keep) {
  const id = await loadPHPRuntime(loader, {
    instantiateWasm(imports, done) { WebAssembly.instantiate(wasm, imports).then(i => done(i, wasm)); return {}; },
    ...(self.demoExtensions ? self.demoExtensions(extra) : {}),
  });
  php = new PHP(id);
  await setPhpIniEntries(php, pack.ini);
  const made = new Set();
  const put = (path, data) => {
    const d = path.slice(0, path.lastIndexOf('/'));
    if (d && !made.has(d)) { php.mkdir(d); made.add(d); }
    php.writeFile(path, data);
  };
  for (const d of pack.dirs) php.mkdir(d);
  for (const [k, v] of Object.entries(pack.text)) put(k, v);
  for (const [k, v] of Object.entries(pack.bin)) if (!keep || !k.startsWith('/data/')) put(k, unb64(v));
  for (const d of ['/data/db', '/data/mail', '/data/sess']) php.mkdir(d);
  if (keep) for (const [k, v] of keep) put(k, v);
  // The engine always says HTTPS=off, which CakePHP 5 takes for https; a web server says nothing.
  put('/internal/shared/preload/http.php', "<?php if (($_SERVER['HTTPS'] ?? '') === 'off') { unset($_SERVER['HTTPS']); }");
}

function saved() {
  const out = [];
  for (const d of ['/data/db', '/data/mail', '/data/sess'])
    for (const n of php.listFiles(d)) out.push([d + '/' + n, php.readFileAsBuffer(d + '/' + n)]);
  return out;
}

const mime = { css: 'text/css', js: 'text/javascript', png: 'image/png', gif: 'image/gif', jpg: 'image/jpeg', svg: 'image/svg+xml', ico: 'image/x-icon', woff: 'font/woff', woff2: 'font/woff2', ttf: 'font/ttf', eot: 'application/vnd.ms-fontobject', html: 'text/html' };
function find(path) { // a static file's place in the pack, or null
  let p; try { p = decodeURIComponent(path.split(/[?#]/)[0]); } catch { return null; }
  for (const [from, to] of pack.statics) if (p.startsWith(from)) {
    const f = to + p.slice(from.length);
    if (f.endsWith('.php')) continue;
    if (f in pack.text || f in pack.bin) return f;
  }
  return null;
}
const textOf = f => f in pack.text ? pack.text[f] : dec.decode(unb64(pack.bin[f]));
function dataUri(f) {
  if (!assets.has(f)) assets.set(f, 'data:' + (mime[f.split('.').pop().toLowerCase()] || 'application/octet-stream') + ';base64,' +
    (f in pack.bin ? pack.bin[f] : btoa(String.fromCharCode(...enc.encode(pack.text[f])))));
  return assets.get(f);
}
const abs = (u, at) => { try { const x = new URL(u, 'http://app.local' + at); return x.host === 'app.local' ? x.pathname + x.search : null; } catch { return null; } };
function css(f, url) {
  if (!assets.has('css:' + f)) assets.set('css:' + f, textOf(f)
    .replace(/@import\s+(?:url\()?["']?([^"')]+)["']?\)?\s*;/g, (m, u) => { const p = abs(u, url), g = p && find(p); return g ? css(g, p) : ''; })
    .replace(/url\(\s*["']?(?!data:)([^"')]+)["']?\s*\)/g, (m, u) => {
      // Old browsers' font formats would only add weight.
      if (/\.(eot|ttf|svg)([?#]|$)/.test(u) && /font/i.test(u)) return 'url(data:,)';
      const p = abs(u, url), g = p && find(p); return g ? `url(${dataUri(g)})` : 'url(data:,)'; })
    .replace(/<\/(style)/gi, '<\\/$1'));
  return assets.get('css:' + f);
}
const attr = (tag, n) => { const m = tag.match(new RegExp('\\s' + n + '\\s*=\\s*("([^"]*)"|\'([^\']*)\'|([^\\s>]+))', 'i')); return m && (m[2] ?? m[3] ?? m[4]).replace(/&amp;/g, '&'); };
// The page has no address of its own, so a script that sends it elsewhere asks the host instead.
const reroute = s => s.replace(/\b(?:window\.|document\.|self\.)?location(?:\.href)?\s*=(?!=)/g, '__app.href =')
  .replace(/\b(?:window\.|document\.|self\.)?location\.(reload|replace|assign)\(/g, '__app.$1(');
function inline(html, at) { // the page with its own scripts, styles and pictures inside it
  let late = ''; // deferred scripts run when the page has been read, which inline ones only do at its end
  const local = u => { const p = u && abs(u, at); return p && [find(p), p]; };
  const page = reroute(html)
    .replace(/<script\b([^>]*\ssrc=[^>]*)>\s*<\/script>/gi, (m, a) => {
      const l = local(attr(a, 'src')); if (!l || !l[0]) return m;
      const code = /jquery|bootstrap|select2/i.test(l[0]) ? textOf(l[0]) : reroute(textOf(l[0])), module = /type=["']?module/i.test(a);
      const tag = `<script${module ? ' type="module"' : ''}>${code.replace(/<\/(script)/gi, '<\\/$1').replace(/<!--/g, '<\\!--')}</script>`;
      if (module || !/\sdefer\b/i.test(a)) return tag;
      late += tag; return ''; })
    .replace(/<link\b[^>]*>/gi, m => {
      if (!/\brel\s*=\s*["']?[^"'>]*stylesheet/i.test(m)) return /\brel\s*=\s*["']?[^"'>]*icon/i.test(m) ? '' : m;
      const l = local(attr(m, 'href')); return l && l[0] ? `<style>${css(...l)}</style>` : ''; })
    .replace(/(<(?:img|input)\b[^>]*?\ssrc=)(["'])(.*?)\2/gi, (m, a, q, u) => { const l = local(u.replace(/&amp;/g, '&')); return l && l[0] ? a + q + dataUri(l[0]) + q : m; });
  const end = late ? page.toLowerCase().lastIndexOf('</body>') : -1;
  return !late ? page : end < 0 ? page + late : page.slice(0, end) + late + page.slice(end);
}
const NOT_YET = `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Not rebuilt yet</title></head><body style="font:17px/1.5 system-ui,sans-serif;margin:0;padding:32px 20px;color:#1c2522"><h1 style="font-size:24px;margin:0 0 8px">Not rebuilt yet</h1><p style="margin:0;max-width:40ch">The old program has this page. The new one gets it in a later version.</p></body></html>`;

function takeMail() {
  const all = php.listFiles('/data/mail').sort(), fresh = all.slice(mails); mails = all.length;
  return fresh.map(n => JSON.parse(php.readFileAsText('/data/mail/' + n)));
}

async function once(method, path, headers, body) {
  const f = method === 'GET' && find(path);
  if (f) return { status: 200, headers: { 'content-type': [mime[f.split('.').pop()] || 'application/octet-stream'] }, bytes: f in pack.text ? enc.encode(pack.text[f]) : unb64(pack.bin[f]) };
  const [, area = '', leaf] = path.split(/[?#]/)[0].split('/');
  if (pack.pending?.includes(`/${area}/${leaf || 'index'}`)) return { status: 501, headers: { 'content-type': ['text/html'] }, bytes: enc.encode(NOT_YET) };
  const h = { host: 'app.local', 'user-agent': 'Mozilla/5.0 (demo)', accept: 'text/html,*/*', 'accept-language': 'en', ...headers };
  if (cookies.size) h.cookie = [...cookies].map(([k, v]) => k + '=' + v).join('; ');
  const opt = { scriptPath: pack.docroot + '/index.php', relativeUri: path, method, headers: h, protocol: 'http',
    $_SERVER: { DOCUMENT_ROOT: pack.docroot, SCRIPT_NAME: '/index.php', PHP_SELF: '/index.php', SCRIPT_FILENAME: pack.docroot + '/index.php',
      REQUEST_URI: path, QUERY_STRING: path.split('?')[1] || '', REMOTE_ADDR: '127.0.0.1', SERVER_NAME: 'app.local', SERVER_PORT: '80', SERVER_PROTOCOL: 'HTTP/1.1' } };
  if (pack.env) opt.env = pack.env;
  if (body) opt.body = typeof body === 'string' ? enc.encode(body) : body;
  let r;
  try { r = await php.run(opt); }
  catch (e) {
    if (e.response) r = e.response; // PHP ended with an error status but answered
    else { const keep = saved(); await boot(keep); throw e; } // the engine itself died: start it again on the same data
  }
  if (r.errors) console.debug('[php]', r.errors);
  for (const c of r.headers['set-cookie'] || []) {
    const [pair, ...at] = c.split(';'), i = pair.indexOf('='), k = pair.slice(0, i).trim(), v = pair.slice(i + 1);
    const gone = v === '' || v === 'deleted' || at.some(a => /^\s*max-age=(0|-)/i.test(a) || (/^\s*expires=/i.test(a) && Date.parse(a.split('=')[1]) < Date.now()));
    gone ? cookies.delete(k) : cookies.set(k, v);
  }
  return { status: r.httpStatusCode, headers: r.headers, bytes: r.bytes };
}

async function request({ method = 'GET', path, headers = {}, body, page }) {
  const t0 = performance.now(), hops = [];
  let r;
  for (let n = 0; ; n++) {
    r = await once(method, path, headers, body);
    const to = r.headers.location?.[0];
    if (!(r.status >= 300 && r.status < 400 && to) || n > 9) break;
    hops.push({ method, path, status: r.status });
    if (r.status !== 307 && r.status !== 308) { method = 'GET'; body = undefined; headers = { ...headers }; delete headers['content-type']; }
    const next = abs(to, path);
    if (!next) break;
    path = next;
  }
  const type = r.headers['content-type']?.[0] || 'text/html', disp = r.headers['content-disposition']?.[0] || '';
  let text = dec.decode(r.bytes);
  if (page && /html/.test(type) && !/attachment/i.test(disp)) text = inline(text, path);
  return { method, path, status: r.status, type, disposition: disp, text, hops, mails: takeMail(), ms: Math.round(performance.now() - t0) };
}

const run = {
  async init({ base, program }) {
    const files = await load(base, program.files);
    postMessage({ t: 'progress', stage: 'start' });
    pack = JSON.parse(dec.decode(files[0]));
    wasm = await WebAssembly.compile(files[1]);
    program.files.slice(2).forEach((f, i) => { extra[f.name] = files[i + 2]; });
    await boot();
    return { label: pack.label };
  },
  request,
  async reset() { cookies.clear(); mails = 0; for (const [k] of saved()) php.unlink(k); for (const [k, v] of Object.entries(pack.bin)) if (k.startsWith('/data/')) php.writeFile(k, unb64(v)); return {}; },
  async php({ code }) { return { text: (await php.run({ code })).text }; }, // for the tests
};
let queue = Promise.resolve();
onmessage = e => {
  const { id, cmd, ...a } = e.data;
  queue = queue.then(() => run[cmd](a)).then(v => postMessage({ t: 'answer', id, v }), x => postMessage({ t: 'answer', id, error: String(x && x.message || x).slice(0, 2000) }));
};
