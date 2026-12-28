// pack.mjs stage out.json meta-json: one plain JSON file of a program's sources, so that anyone
// can read what is published. Text stays text; everything else is base64.
import { readFileSync, readdirSync, writeFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
const [stage, out, meta] = process.argv.slice(2);
const text = {}, bin = {}, dirs = [];
const strict = new TextDecoder('utf-8', { fatal: true });
(function walk(rel) {
  const names = readdirSync(join(stage, rel)).sort();
  if (!names.length) dirs.push('/' + rel);
  for (const n of names) {
    const r = rel ? rel + '/' + n : n;
    if (statSync(join(stage, r)).isDirectory()) { walk(r); continue; }
    const b = readFileSync(join(stage, r));
    try { if (b.includes(0)) throw 0; text['/' + r] = strict.decode(b); if (!Buffer.from(text['/' + r]).equals(b)) throw 0; }
    catch { delete text['/' + r]; bin['/' + r] = b.toString('base64'); }
  }
})('');
const j = JSON.stringify({ ...JSON.parse(meta), dirs, bin, text: 0 });
const lines = Object.entries(text).map(([k, v]) => JSON.stringify(k) + ':' + JSON.stringify(v)).join(',\n');
writeFileSync(out, j.replace(/"text":0}$/, () => '"text":{\n' + lines + '\n}}\n'));
console.log(out, (statSync(out).size / 1e6).toFixed(1) + ' MB', Object.keys(text).length + Object.keys(bin).length, 'files');
