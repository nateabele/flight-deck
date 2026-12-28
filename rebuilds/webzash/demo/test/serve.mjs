// serve.mjs [port]: dist/ as the host page would serve it. "/" is the outer page, whose frame is
// sandboxed; ?opaque=1 leaves out allow-same-origin.
import { createServer } from 'node:http';
import { createReadStream, statSync } from 'node:fs';
import { extname, normalize } from 'node:path';
const dist = new URL('../dist/', import.meta.url).pathname;
const type = { '.html': 'text/html', '.js': 'text/javascript', '.json': 'application/json', '.wasm': 'application/wasm' };
const CSP = "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval' https://cdn.jsdelivr.net https://unpkg.com https://cdnjs.cloudflare.com; style-src 'self' 'unsafe-inline'; img-src data: blob: 'self'; worker-src blob: 'self'; connect-src 'self'; font-src 'self' data:";
export const serve = port => new Promise(ok => { const s = createServer((q, r) => {
  const u = new URL(q.url, 'http://x');
  if (u.pathname === '/outer') {
    const inner = new URLSearchParams(u.search); inner.delete('opaque');
    r.setHeader('content-type', 'text/html');
    return r.end(`<!DOCTYPE html><meta name="viewport" content="width=device-width"><style>body{margin:0}iframe{border:0;width:100%;height:100vh;display:block}</style><iframe sandbox="allow-scripts ${u.searchParams.get('opaque') ? '' : 'allow-same-origin'} allow-forms" src="/index.html?${inner.toString().replace(/&/g, '&amp;')}"></iframe>`);
  }
  try {
    const f = dist + normalize(u.pathname).slice(1), n = statSync(f); if (!n.isFile()) throw 0;
    r.writeHead(200, { 'content-type': type[extname(f)] || 'application/octet-stream', 'content-length': n.size, 'content-security-policy': CSP, ...(process.env.NO_CORS ? {} : { 'access-control-allow-origin': '*' }) });
    createReadStream(f).pipe(r);
  } catch { r.writeHead(404).end(); }
}).listen(port, '127.0.0.1', () => ok(s)); });
if (process.argv[1] === new URL(import.meta.url).pathname) { const p = +process.argv[2] || 8123; await serve(p); console.log(`http://127.0.0.1:${p}/outer`); }
